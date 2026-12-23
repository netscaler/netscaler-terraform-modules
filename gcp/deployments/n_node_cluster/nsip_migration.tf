# =============================================================================
# NSIP migration: client subnet -> management subnet, on NSVLAN
#
# nic0 is the client NIC (GCP ALB / instance groups use nic0), and a VPX takes
# its boot-time NSIP from nic0. So every node first comes up managed on its
# CLIENT address. Before the cluster forms, each node is moved to its
# management-subnet address (nic1, ADC 1/1) on NSVLAN:
#
#   set ns config -IPAddress <mgmt ip> -netmask <mgmt mask>
#                 -nsvlan 10 -ifnum 1/1 -tagged NO
#   add route 0.0.0.0 0.0.0.0 <mgmt subnet gateway>
#                               <- moving the NSIP drops the boot-time default
#                                  route (via the client gateway); add it back
#                                  via the management gateway before the save
#   save ns config
#   reboot                      <- NSIP and NSVLAN changes need a reboot
#   wait until NITRO login works on <mgmt ip>
#
# From then on everything -- cluster formation, the CLIP, all SNIPs -- uses
# the management addresses.
#
# Why curl and not citrixadc_nsconfig_update: the set ns config call is the
# same, but a provider resource has two problems here. A provider cannot be
# picked per count index, so it would need 32 hand-written copies pinned to the
# node aliases in providers.tf. Worse, once the NSIP has moved, the client
# address stops answering NITRO, so every later plan or destroy would fail to
# refresh the resource with an i/o timeout. Same reasoning, and the same
# stdin-only password handling, as password_reset.tf.
#
# Idempotent: a node that already answers on its management IP is left alone.
# Output goes to nsip_migration_logs/node<N>.log (Terraform hides provisioner
# output that touches a sensitive value). The password is never written there.
# =============================================================================

resource "terraform_data" "nsip_migration" {
  count = local.node_count

  # A new instance boots on its client address again, so migrate it again.
  triggers_replace = google_compute_instance.adc[count.index].instance_id

  depends_on = [
    terraform_data.password_reset,
    time_sleep.adc_boot,
  ]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]

    environment = {
      BOOT_URL = "http://${local.client_ips[count.index]}"
      NEW_IP   = local.nsips[count.index]
      NEW_MASK = local.management_netmask
      NEW_GW   = local.management_gateway
      NSVLAN   = var.nsvlan_id
      IFNUM    = var.nsvlan_interface
      TAGGED   = var.nsvlan_tagged
      ADC_USER = var.adc_admin_username
      ADC_PASS = var.adc_admin_password
      DEADLINE = var.nsip_migration_timeout
      LOG      = "${path.module}/nsip_migration_logs/node${count.index}.log"
    }

    command = <<-EOT
      set -u
      mkdir -p "$(dirname "$LOG")" && : > "$LOG"
      log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*" >> "$LOG"; }
      field() { printf '%s' "$2" | sed -n "s/.*\"$1\": *\"\{0,1\}\([^\",}]*\).*/\1/p"; }

      if ! command -v curl >/dev/null 2>&1; then
        log "FAILED: no curl on the Terraform host"
        exit 1
      fi

      # $1 base URL. Password goes to curl on stdin, never on the command line.
      login() {
        printf '{"login":{"username":"%s","password":"%s"}}' "$ADC_USER" "$ADC_PASS" |
          curl -s -m 20 -X POST -H 'Content-Type: application/json' \
               --data-binary @- "$1/nitro/v1/config/login" 2>/dev/null || true
      }

      # $1 method, $2 base URL, $3 session id, $4 path; JSON body on stdin.
      # Appends HTTP=<code> so an empty body can still be judged.
      nitro() {
        curl -s -m 60 -X "$1" -H 'Content-Type: application/json' \
             -H "Cookie: NITRO_AUTH_TOKEN=$3" --data-binary @- \
             -w '\nHTTP=%%{http_code}' "$2/nitro/v1/config/$4" 2>/dev/null || true
      }

      # HTTP 2xx and errorcode 0 (or no errorcode at all).
      ok() {
        code=$(printf '%s' "$1" | sed -n 's/^HTTP=//p')
        ec=$(field errorcode "$1")
        case "$code" in
          2*) [ -z "$ec" ] || [ "$ec" = 0 ] ;;
          *)  return 1 ;;
        esac
      }

      NEW_URL="http://$NEW_IP"
      log "migrating NSIP: $BOOT_URL -> $NEW_IP/$NEW_MASK, NSVLAN $NSVLAN on $IFNUM (tagged $TAGGED), default route via $NEW_GW"

      r=$(login "$NEW_URL")
      if [ "$(field errorcode "$r")" = 0 ]; then
        log "ok: already answering on $NEW_URL -- nothing to do"
        exit 0
      fi

      start=$(date +%s)
      while :; do
        r=$(login "$BOOT_URL")
        [ "$(field errorcode "$r")" = 0 ] && break
        if [ $(( $(date +%s) - start )) -ge "$DEADLINE" ]; then
          log "FAILED: no login on $BOOT_URL: errorcode=$(field errorcode "$r") $(field message "$r")"
          exit 1
        fi
        sleep 10
      done
      sid=$(field sessionid "$r")

      r=$(printf '{"nsconfig":{"ipaddress":"%s","netmask":"%s","nsvlan":%s,"ifnum":["%s"],"tagged":"%s"}}' \
            "$NEW_IP" "$NEW_MASK" "$NSVLAN" "$IFNUM" "$TAGGED" | nitro PUT "$BOOT_URL" "$sid" nsconfig)
      log "set ns config: $(printf '%s' "$r" | tr '\n' ' ')"
      ok "$r" || { log "FAILED: set ns config was rejected"; exit 1; }

      # Moving the NSIP drops the default route the node learned at boot via
      # the client subnet gateway. Add one via the management subnet gateway
      # before saving, so it is in ns.conf. 273 = route already exists.
      r=$(printf '{"route":{"network":"0.0.0.0","netmask":"0.0.0.0","gateway":"%s"}}' "$NEW_GW" |
            nitro POST "$BOOT_URL" "$sid" route)
      log "add route 0.0.0.0 0.0.0.0 $NEW_GW: $(printf '%s' "$r" | tr '\n' ' ')"
      if ! ok "$r" && [ "$(field errorcode "$r")" != 273 ]; then
        log "FAILED: add default route was rejected"
        exit 1
      fi

      r=$(printf '{"nsconfig":{}}' | nitro POST "$BOOT_URL" "$sid" "nsconfig?action=save")
      log "save ns config: $(printf '%s' "$r" | tr '\n' ' ')"
      ok "$r" || { log "FAILED: save ns config was rejected"; exit 1; }

      # The connection drops as the node goes down, so the answer is only logged.
      r=$(printf '{"reboot":{"warm":false}}' | nitro POST "$BOOT_URL" "$sid" reboot)
      log "reboot issued: $(printf '%s' "$r" | tr '\n' ' ')"

      sleep 60
      start=$(date +%s)
      while :; do
        r=$(login "$NEW_URL")
        if [ "$(field errorcode "$r")" = 0 ]; then
          log "ok: node answers on $NEW_URL, $(( $(date +%s) - start + 60 ))s after the reboot"
          exit 0
        fi
        if [ $(( $(date +%s) - start )) -ge "$DEADLINE" ]; then
          log "FAILED: no login on $NEW_URL $${DEADLINE}s after the reboot (last: errorcode=$(field errorcode "$r") $(field message "$r"))"
          exit 1
        fi
        sleep 15
      done
    EOT
  }
}
