#!/usr/bin/env bash
#
# Rebuild the Sentieon license server on the latest hardened AMI.
#
# The server's primary network interface (ENI) is kept across rebuilds,
# so the private IP, subnet, VPC and security group never change.
# The old instance and its root volume are deleted; nothing on them is kept.
# See README.md in this folder for the one-time setup.
#
# Usage:
#   scripts/sentieon/rebuild.sh <config.env> [options]
#
#   --rehearse             test the new AMI on a throwaway instance; the real server is not touched
#   --license-file <path>  the .lic file (default: scripts/sentieon/$LICENSE_FILENAME)
#   --ami <id>             use this AMI instead of the newest one matching AMI_NAME_PREFIX
#                          (also the way to roll back to the previous AMI)
#   --yes                  don't ask for confirmation

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() { sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
need_value() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }

#######################################################################
#   Arguments and config
#######################################################################
CONFIG=""; AMI_ID=""; LICENSE_FILE=""; REHEARSE=0; YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --ami) need_value "$@"; AMI_ID=$2; shift 2 ;;
        --license-file) need_value "$@"; LICENSE_FILE=$2; shift 2 ;;
        --rehearse) REHEARSE=1; shift ;;
        --yes) YES=1; shift ;;
        -h|--help) usage ;;
        -*) die "unknown option $1" ;;
        *) [ -z "$CONFIG" ] || usage; CONFIG="$1"; shift ;;
    esac
done
[ -n "$CONFIG" ] || usage
[ -f "$CONFIG" ] || die "config file $CONFIG not found"

set -a
# shellcheck disable=SC1090
. "$CONFIG"
set +a

for var in AWS_REGION ENI_ID EXPECTED_PRIVATE_IP EXPECTED_SG INSTANCE_PROFILE INSTANCE_TYPE \
           AMI_NAME_PREFIX SENTIEON_URL SENTIEON_VERSION LICENSE_FILENAME \
           LICENSE_PORT NAME_TAG; do
    [ -n "${!var:-}" ] || die "$var is not set in $CONFIG"
done
SENTIEON_SHA256="${SENTIEON_SHA256:-}"
ALLOW_CFN_STACK="${ALLOW_CFN_STACK:-}"
STARTUP_SCRIPT="${STARTUP_SCRIPT:-}"
[ -z "$STARTUP_SCRIPT" ] || [[ "$STARTUP_SCRIPT" == /* ]] \
    || die "STARTUP_SCRIPT must be an absolute path on the image, got '$STARTUP_SCRIPT'"
LICENSE_FILE="${LICENSE_FILE:-$SCRIPT_DIR/$LICENSE_FILENAME}"

AWS="aws --region $AWS_REGION"
for cmd in aws python3 curl; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required"
done

#######################################################################
#   Helpers
#######################################################################

# CLI waiters give up after about 10 minutes; allow up to 30
wait_instance() {
    local waiter=$1 instance_id=$2 i
    for i in 1 2 3; do
        $AWS ec2 wait "$waiter" --instance-ids "$instance_id" && return 0
    done
    return 1
}

# Wait until the instance reports Online in SSM
wait_for_ssm() {
    local instance_id=$1 status i
    log "Waiting for $instance_id to come online in SSM"
    for i in $(seq 1 60); do
        status=$($AWS ssm describe-instance-information \
            --filters "Key=InstanceIds,Values=$instance_id" \
            --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
        [ "$status" = "Online" ] && return 0
        sleep 10
    done
    echo "ERROR: $instance_id did not come online in SSM within 10 minutes" >&2
    return 1
}

# Check that an EC2 call would be allowed, without making it
dry_run() {
    local out
    out=$("$@" --dry-run 2>&1) && return 0
    case "$out" in *DryRunOperation*) return 0 ;; esac
    die "this AWS call would fail, so nothing was changed: ${*:4}
$out"
}

# Tag specifications (JSON) for the new instance and its volume: the current
# server's own tags, so tags required by account policies carry over
# (aws:* tags are reserved), plus Name and any extra Key=Value pairs.
# $1 = Name, rest = Key=Value
tag_specs() {
    python3 - "$OLD_TAGS" "$@" <<'EOF'
import json, sys
old, name, extra = sys.argv[1], sys.argv[2], sys.argv[3:]
tags = {t["Key"]: t["Value"] for t in (json.loads(old) or []) if not t["Key"].startswith("aws:")}
tags["Name"] = name
tags.update(kv.split("=", 1) for kv in extra)
tag_list = [{"Key": k, "Value": v} for k, v in tags.items()]
print(json.dumps([{"ResourceType": t, "Tags": tag_list} for t in ("instance", "volume")]))
EOF
}

# Run a script on the instance through SSM, print its output, return its status.
# $1 = instance id, $2 = script file, remaining args = VAR=value to export first
run_on_instance() {
    local instance_id=$1 script=$2; shift 2
    local params command_id status=Pending errors=0 i
    params=$(mktemp)
    python3 - "$script" "$@" > "$params" <<'EOF'
import json, shlex, sys
script, assignments = sys.argv[1], sys.argv[2:]
exports = [f"export {a.split('=', 1)[0]}={shlex.quote(a.split('=', 1)[1])}" for a in assignments]
with open(script) as f:
    body = f.read()
print(json.dumps({"commands": ["\n".join(exports + [body])], "executionTimeout": ["1800"]}))
EOF
    command_id=$($AWS ssm send-command --instance-ids "$instance_id" \
        --document-name AWS-RunShellScript --comment "sentieon license server setup" \
        --parameters "file://$params" --query Command.CommandId --output text) || command_id=""
    rm -f "$params"
    [ -n "$command_id" ] || { echo "ERROR: ssm send-command failed" >&2; return 1; }

    for i in $(seq 1 200); do
        sleep 10
        if status=$($AWS ssm get-command-invocation --command-id "$command_id" \
                --instance-id "$instance_id" --query Status --output text 2>/dev/null); then
            errors=0
        else
            # the invocation can take a moment to appear after send-command
            status=Pending; errors=$((errors + 1))
            [ "$errors" -lt 12 ] || { echo "ERROR: cannot read the result of SSM command $command_id" >&2; return 1; }
        fi
        case "$status" in
            Pending|InProgress|Delayed) continue ;;
            *) break ;;
        esac
    done
    $AWS ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
        --query StandardOutputContent --output text
    $AWS ssm get-command-invocation --command-id "$command_id" --instance-id "$instance_id" \
        --query StandardErrorContent --output text >&2
    [ "$status" = "Success" ]
}

# Run the script IT ships on the image (STARTUP_SCRIPT, if set) once on a new
# instance, before the license server is set up. A failure doesn't stop the
# rebuild, so the license server still comes up; it is reported at the end.
STARTUP_FAILED=0
run_startup_script() {
    local instance_id=$1 wrapper rc=0
    [ -n "$STARTUP_SCRIPT" ] || return 0
    log "Running startup script $STARTUP_SCRIPT on $instance_id (can take several minutes)"
    wrapper=$(mktemp)
    cat > "$wrapper" <<'EOF'
[ -f "$STARTUP_SCRIPT" ] || { echo "ERROR: $STARTUP_SCRIPT is not on this image" >&2; exit 1; }
start=$(date +%s)
bash "$STARTUP_SCRIPT"
rc=$?
echo "[startup] $STARTUP_SCRIPT exited with status $rc after $(( $(date +%s) - start ))s"
exit $rc
EOF
    run_on_instance "$instance_id" "$wrapper" "STARTUP_SCRIPT=$STARTUP_SCRIPT" || rc=1
    rm -f "$wrapper"
    if [ $rc -ne 0 ]; then
        STARTUP_FAILED=1
        echo "WARNING: startup script $STARTUP_SCRIPT FAILED (see output above); setting up the license server anyway" >&2
    fi
}

# Added to error messages once the startup script has failed
startup_note() {
    [ $STARTUP_FAILED = 0 ] || printf '\n%s' "The startup script failed as well; re-run it by hand: sudo bash $STARTUP_SCRIPT"
}

#######################################################################
#   1. Preflight (nothing is changed here)
#######################################################################
log "Preflight (read-only)"
ACCOUNT=$($AWS sts get-caller-identity --query Account --output text) || die "AWS credentials are not working"

if [ -z "$AMI_ID" ]; then
    read -r AMI_ID AMI_CREATED AMI_NAME < <($AWS ec2 describe-images --executable-users self \
        --filters "Name=name,Values=${AMI_NAME_PREFIX}*" "Name=state,Values=available" \
        --query 'sort_by(Images,&CreationDate)[-1].[ImageId,CreationDate,Name]' --output text) \
        || die "could not list AMIs"
    [ -n "$AMI_ID" ] && [ "$AMI_ID" != "None" ] || die "no AMI named ${AMI_NAME_PREFIX}* is shared with this account"
else
    read -r AMI_STATE AMI_CREATED AMI_NAME < <($AWS ec2 describe-images --image-ids "$AMI_ID" \
        --query 'Images[0].[State,CreationDate,Name]' --output text) || die "AMI $AMI_ID not found"
    [ "$AMI_STATE" = "available" ] || die "AMI $AMI_ID is $AMI_STATE, not available"
fi
# Name of the new instance: NAME_TAG plus the AMI's date, taken from the AMI name
# (e.g. <prefix>-2026-10-19), or its creation date if the name has none
AMI_DATE=$(echo "$AMI_NAME" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | tail -1 || true)
[ -n "$AMI_DATE" ] || AMI_DATE=${AMI_CREATED%%T*}
NEW_NAME="$NAME_TAG-$AMI_DATE"

read -r ENI_IP ENI_SUBNET ENI_VPC ENI_STATUS OLD_INSTANCE ENI_INDEX ENI_DOT ENI_SGS < <($AWS ec2 describe-network-interfaces \
    --network-interface-ids "$ENI_ID" \
    --query 'NetworkInterfaces[0].[PrivateIpAddress,SubnetId,VpcId,Status,Attachment.InstanceId,Attachment.DeviceIndex,Attachment.DeleteOnTermination,join(`,`,Groups[].GroupId)]' \
    --output text) || die "ENI $ENI_ID not found"

[ "$ENI_IP" = "$EXPECTED_PRIVATE_IP" ] || die "ENI private IP is $ENI_IP, expected $EXPECTED_PRIVATE_IP"
[ "$ENI_SGS" = "$EXPECTED_SG" ] || die "ENI security groups are $ENI_SGS, expected $EXPECTED_SG"

OLD_AMI_ID=""; OLD_AMI_NAME="-"; OLD_PROFILE="-"; OLD_TYPE="-"; OLD_TAGS="null"; OLD_VOLUMES=""; CFN_STACK="-"
if [ "$ENI_STATUS" = "in-use" ]; then
    [[ "$OLD_INSTANCE" =~ ^i-[0-9a-f]+$ ]] || die "ENI $ENI_ID is attached to '$OLD_INSTANCE', not to an EC2 instance"
    [ "$ENI_INDEX" = "0" ] || die "ENI $ENI_ID is not the primary interface of $OLD_INSTANCE (device index $ENI_INDEX)"
    [ "$ENI_DOT" = "False" ] || die "ENI would be deleted with the old instance (DeleteOnTermination=$ENI_DOT); see README one-time setup"

    read -r OLD_AMI_ID OLD_TYPE OLD_PROFILE OLD_ENI_COUNT < <($AWS ec2 describe-instances --instance-ids "$OLD_INSTANCE" \
        --query 'Reservations[0].Instances[0].[ImageId,InstanceType,IamInstanceProfile.Arn,length(NetworkInterfaces)]' \
        --output text) || die "could not describe $OLD_INSTANCE"
    [ "$OLD_ENI_COUNT" = "1" ] \
        || die "$OLD_INSTANCE has $OLD_ENI_COUNT network interfaces; this script only handles the license server ENI"
    OLD_AMI_NAME=$($AWS ec2 describe-images --image-ids "$OLD_AMI_ID" --query 'Images[0].Name' \
        --output text 2>/dev/null || echo "unknown")
    case "$OLD_PROFILE" in
        */"$INSTANCE_PROFILE") ;;
        *) echo "WARNING: current instance profile is $OLD_PROFILE, config says $INSTANCE_PROFILE" ;;
    esac

    OLD_TAGS=$($AWS ec2 describe-instances --instance-ids "$OLD_INSTANCE" \
        --query 'Reservations[0].Instances[0].Tags' --output json)
    # An Auto Scaling group would replace the instance on its own. A CloudFormation stack is
    # accepted only when the config names it (the stack then lists the instance as deleted).
    IFS=$'\t' read -r ASG_NAME CFN_STACK < <(python3 -c '
import json, sys
tags = {t["Key"]: t["Value"] for t in (json.loads(sys.argv[1]) or [])}
print(tags.get("aws:autoscaling:groupName", "-") + "\t" + tags.get("aws:cloudformation:stack-name", "-"))' "$OLD_TAGS")
    [ "$ASG_NAME" = "-" ] \
        || die "$OLD_INSTANCE belongs to Auto Scaling group $ASG_NAME, which would replace it on its own"
    if [ "$CFN_STACK" != "-" ] && [ "$CFN_STACK" != "$ALLOW_CFN_STACK" ]; then
        die "$OLD_INSTANCE was created by CloudFormation stack $CFN_STACK. If that stack won't be updated again, set ALLOW_CFN_STACK=$CFN_STACK in $CONFIG (see README)"
    fi

    # Volumes: those with DeleteOnTermination=true go away with the instance
    OLD_VOLUMES=$($AWS ec2 describe-instances --instance-ids "$OLD_INSTANCE" \
        --query 'Reservations[0].Instances[0].BlockDeviceMappings[].[Ebs.VolumeId,DeviceName,Ebs.DeleteOnTermination]' \
        --output text)
elif [ "$ENI_STATUS" = "available" ]; then
    OLD_INSTANCE="none"
    echo "NOTE: ENI is not attached to any instance (e.g. a previous rebuild stopped halfway)"
else
    die "ENI status is $ENI_STATUS"
fi

[ -s "$LICENSE_FILE" ] || die "license file $LICENSE_FILE not found or empty (put it there or pass --license-file)"
# Sent to the instance inside the SSM command; never printed
LICENSE_B64=$(python3 -c 'import base64, sys; print(base64.b64encode(open(sys.argv[1], "rb").read()).decode())' "$LICENSE_FILE")
curl -sfI "$SENTIEON_URL" >/dev/null || die "Sentieon download $SENTIEON_URL is not reachable"

CONFIGURE_ARGS=(
    "SENTIEON_URL=$SENTIEON_URL" "SENTIEON_VERSION=$SENTIEON_VERSION"
    "SENTIEON_SHA256=$SENTIEON_SHA256" "LICENSE_B64=$LICENSE_B64"
    "LICENSE_FILENAME=$LICENSE_FILENAME" "LICENSE_PORT=$LICENSE_PORT"
)

if [ $REHEARSE = 1 ]; then
    INSTANCE_TAGS=$(tag_specs "$NEW_NAME-rehearsal")
else
    INSTANCE_TAGS=$(tag_specs "$NEW_NAME" "sentieon:ami-name=$AMI_NAME" "sentieon:rebuilt=$(date +%Y-%m-%d)")
fi

# Permission and parameter checks for the calls the swap makes (--dry-run changes nothing),
# so a missing permission stops the script here and not after the old server is gone.
# A rehearsal runs them too, so it also tells you whether the real rebuild is allowed.
log "Checking permissions (dry run)"
dry_run $AWS ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
    --iam-instance-profile "Name=$INSTANCE_PROFILE" \
    --subnet-id "$ENI_SUBNET" --security-group-ids "$EXPECTED_SG" --no-associate-public-ip-address \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --tag-specifications "$INSTANCE_TAGS"
[ "$OLD_INSTANCE" = "none" ] || dry_run $AWS ec2 terminate-instances --instance-ids "$OLD_INSTANCE"

#######################################################################
#   2. Confirm
#######################################################################
CARRIED=$(python3 -c '
import json, sys
print(", ".join(t["Key"] for t in (json.loads(sys.argv[1]) or [])
                if not t["Key"].startswith("aws:")) or "none")' "$OLD_TAGS")

echo
echo "Account:          $ACCOUNT"
echo "Mode:             $([ $REHEARSE = 1 ] && echo "REHEARSAL (throwaway instance, real server untouched)" || echo "REBUILD")"
echo "Current instance: $OLD_INSTANCE ($OLD_TYPE)"
echo "Current AMI:      $OLD_AMI_NAME ($OLD_AMI_ID)"
echo "New AMI:          $AMI_NAME ($AMI_ID)"
echo "New name:         $NEW_NAME$([ $REHEARSE = 1 ] && echo "-rehearsal")"
echo "ENI:              $ENI_ID  IP $ENI_IP  SG $ENI_SGS"
echo "Subnet / VPC:     $ENI_SUBNET / $ENI_VPC"
echo "Profile / type:   $INSTANCE_PROFILE / $INSTANCE_TYPE"
echo "Sentieon:         $SENTIEON_VERSION"
echo "License file:     $LICENSE_FILE"
echo "Startup script:   ${STARTUP_SCRIPT:-none}"
echo "Tags carried over: $CARRIED"
echo
if [ $REHEARSE = 1 ]; then
    echo "A throwaway instance is launched, runs the startup script (if any), is configured and"
    echo "terminated. Nothing else is changed."
else
    echo "What happens:"
    if [ "$OLD_INSTANCE" != "none" ]; then
        echo "  - $OLD_INSTANCE is TERMINATED. Sentieon jobs fail until the new server is up."
        if [ "$CFN_STACK" != "-" ]; then
            echo "      CloudFormation stack $CFN_STACK will list it as deleted (ALLOW_CFN_STACK)"
        fi
        while read -r vol dev dot; do
            [ -n "$vol" ] || continue
            if [ "$dot" = "True" ]; then
                echo "      volume $vol ($dev) is DELETED with it"
            else
                echo "      volume $vol ($dev) is kept, detached"
            fi
        done <<< "$OLD_VOLUMES"
        echo "      ENI $ENI_ID (IP, security group) is kept"
    fi
    echo "  - a new instance is launched from $AMI_ID with ENI $ENI_ID"
    [ -z "$STARTUP_SCRIPT" ] || echo "  - $STARTUP_SCRIPT runs on it (can take several minutes)"
    echo "  - the license server is set up, started and verified"
fi
echo
if [ $YES = 0 ]; then
    while true; do
        read -r -p "Continue? [y/n]: " yn
        case $yn in
            [Yy]*) break ;;
            [Nn]*) exit 1 ;;
            *) echo "Please answer yes or no." ;;
        esac
    done
fi

#######################################################################
#   Rehearsal: throwaway instance in the same subnet and SG
#######################################################################
# No public IP, like the real server: an existing ENI can't get an AWS-assigned
# public IP at launch, so the rehearsal must reach SSM and the download without one
if [ $REHEARSE = 1 ]; then
    TEST_INSTANCE=$($AWS ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
        --iam-instance-profile "Name=$INSTANCE_PROFILE" \
        --subnet-id "$ENI_SUBNET" --security-group-ids "$EXPECTED_SG" --no-associate-public-ip-address \
        --metadata-options HttpTokens=required,HttpEndpoint=enabled \
        --tag-specifications "$INSTANCE_TAGS" \
        --query 'Instances[0].InstanceId' --output text)
    trap 'log "Terminating rehearsal instance $TEST_INSTANCE"; $AWS ec2 terminate-instances --instance-ids "$TEST_INSTANCE" >/dev/null' EXIT
    log "Launched rehearsal instance $TEST_INSTANCE"
    wait_instance instance-status-ok "$TEST_INSTANCE" || die "REHEARSAL FAILED: $TEST_INSTANCE did not pass its status checks"
    wait_for_ssm "$TEST_INSTANCE" || die "REHEARSAL FAILED: no SSM connection"
    run_startup_script "$TEST_INSTANCE"
    log "Configuring (licsrvr is not started: the license is bound to the real server's IP)"
    run_on_instance "$TEST_INSTANCE" "$SCRIPT_DIR/configure-instance.sh" \
        "${CONFIGURE_ARGS[@]}" "SKIP_LICENSE_START=1" \
        || die "REHEARSAL FAILED for $AMI_NAME (see output above); the real server was not touched"
    [ $STARTUP_FAILED = 0 ] \
        || die "REHEARSAL FAILED for $AMI_NAME: the startup script failed (see output above), the configuration worked. The real server was not touched"
    log "REHEARSAL PASSED for $AMI_NAME"
    exit 0
fi

ROLLBACK="scripts/sentieon/rebuild.sh $CONFIG --ami ${OLD_AMI_ID:-<previous-ami-id>}"

#######################################################################
#   3. Swap the instance
#######################################################################
if [ "$OLD_INSTANCE" != "none" ]; then
    # Re-check right before the point of no return
    read -r NOW_INSTANCE NOW_DOT < <($AWS ec2 describe-network-interfaces --network-interface-ids "$ENI_ID" \
        --query 'NetworkInterfaces[0].Attachment.[InstanceId,DeleteOnTermination]' --output text) \
        || die "could not re-check ENI $ENI_ID; nothing was terminated"
    [ "$NOW_INSTANCE" = "$OLD_INSTANCE" ] && [ "$NOW_DOT" = "False" ] \
        || die "ENI $ENI_ID changed since the preflight (instance $NOW_INSTANCE, DeleteOnTermination=$NOW_DOT); nothing was terminated"

    log "Terminating $OLD_INSTANCE"
    $AWS ec2 terminate-instances --instance-ids "$OLD_INSTANCE" >/dev/null \
        || die "could not terminate $OLD_INSTANCE; it is still running"
    wait_instance instance-terminated "$OLD_INSTANCE" || die "$OLD_INSTANCE did not terminate"
    for i in $(seq 1 30); do
        [ "$($AWS ec2 describe-network-interfaces --network-interface-ids "$ENI_ID" \
            --query 'NetworkInterfaces[0].Status' --output text)" = "available" ] && break
        [ "$i" -lt 30 ] || die "ENI $ENI_ID did not become available. Re-run this script once it is"
        sleep 10
    done
fi

log "Launching $AMI_NAME with ENI $ENI_ID"
NEW_INSTANCE=$($AWS ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
    --iam-instance-profile "Name=$INSTANCE_PROFILE" \
    --network-interfaces "DeviceIndex=0,NetworkInterfaceId=$ENI_ID" \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --tag-specifications "$INSTANCE_TAGS" \
    --query 'Instances[0].InstanceId' --output text) \
    || die "launch FAILED; the ENI is free and unchanged. Fix the problem and re-run this script"
log "Launched $NEW_INSTANCE"

wait_instance instance-running "$NEW_INSTANCE" || die "$NEW_INSTANCE did not start. Re-run, or roll back: $ROLLBACK"
# Keep the ENI for the next rebuild (an existing ENI attached at launch defaults to false; make sure)
read -r ATTACHMENT_ID NEW_DOT < <($AWS ec2 describe-network-interfaces --network-interface-ids "$ENI_ID" \
    --query 'NetworkInterfaces[0].Attachment.[AttachmentId,DeleteOnTermination]' --output text) \
    || die "could not read the ENI attachment; check DeleteOnTermination of $ENI_ID by hand"
if [ "$NEW_DOT" != "False" ]; then
    $AWS ec2 modify-network-interface-attribute --network-interface-id "$ENI_ID" \
        --attachment "AttachmentId=$ATTACHMENT_ID,DeleteOnTermination=false"
fi

wait_instance instance-status-ok "$NEW_INSTANCE" \
    || die "$NEW_INSTANCE did not pass its status checks. Re-run, or roll back: $ROLLBACK"
wait_for_ssm "$NEW_INSTANCE" || die "no SSM connection to $NEW_INSTANCE. Re-run, or roll back: $ROLLBACK"

#######################################################################
#   4. Startup script, 5. configure and 6. verify
#######################################################################
run_startup_script "$NEW_INSTANCE"

log "Configuring $NEW_INSTANCE"
run_on_instance "$NEW_INSTANCE" "$SCRIPT_DIR/configure-instance.sh" \
    "${CONFIGURE_ARGS[@]}" "LICENSE_IP=$EXPECTED_PRIVATE_IP" \
    || die "configuration FAILED (see output above). Fix and re-run, or roll back: $ROLLBACK$(startup_note)"

log "Verifying"
VERIFY=$(mktemp)
cat > "$VERIFY" <<'EOF'
set -u
fail=0
ok()  { echo "OK   $*"; }
bad() { echo "FAIL $*"; fail=1; }
listening() {
    ss -tln | awk '{print $4}' | grep -qE "^($LICENSE_IP|0\.0\.0\.0|\*|\[::\]):$LICENSE_PORT\$"
}
for _ in 1 2 3 4 5 6; do listening && break; sleep 5; done
listening && ok "listening on $LICENSE_IP:$LICENSE_PORT" || bad "nothing listening on port $LICENSE_PORT"
nft list chain inet filter input | grep -q "tcp dport $LICENSE_PORT accept" \
    && ok "nftables allows $LICENSE_PORT" || bad "nftables rule for $LICENSE_PORT missing"
systemctl is-enabled --quiet sentieon-licsrvr && ok "licsrvr starts at boot" || bad "sentieon-licsrvr not enabled"
/opt/sentieon/sentieon-genomics-$SENTIEON_VERSION/bin/sentieon licclnt ping -s "$LICENSE_IP:$LICENSE_PORT" \
    && ok "licclnt ping" || bad "licclnt ping"
exit $fail
EOF
if run_on_instance "$NEW_INSTANCE" "$VERIFY" "LICENSE_IP=$EXPECTED_PRIVATE_IP" \
    "LICENSE_PORT=$LICENSE_PORT" "SENTIEON_VERSION=$SENTIEON_VERSION"; then
    rm -f "$VERIFY"
    log "PASS: license server $NEW_INSTANCE is serving on $EXPECTED_PRIVATE_IP:$LICENSE_PORT ($AMI_NAME)"
else
    rm -f "$VERIFY"
    die "verification FAILED. Roll back with: $ROLLBACK$(startup_note)"
fi
[ $STARTUP_FAILED = 0 ] \
    || die "the license server is serving, but the startup script $STARTUP_SCRIPT FAILED (see output above). Re-run it on $NEW_INSTANCE by hand (Session Manager): sudo bash $STARTUP_SCRIPT"
