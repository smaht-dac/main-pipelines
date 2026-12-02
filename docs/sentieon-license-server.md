# Sentieon license server

How to set up (or rebuild) the Sentieon license server that the SMaHT pipelines use, on the IT-provided hardened RHEL 9 image.

> **TL;DR:** the hardened image runs an `nftables` firewall that drops every inbound connection except SSH. If clients time out on port 8990 even though the security group and Reachability Analyzer look fine, open the port in `nftables` ([step 6](#6-open-port-8990-in-the-host-firewall-nftables)).

## Overview

```
workflow EC2 (Tibanna)  ──TCP 8990──▶  license server EC2 (licsrvr)
  SENTIEON_LICENSE=<private-ip>:8990
```

- `licsrvr` runs on a small EC2 instance in the pipelines VPC.
- Workflow instances reach it at `<private-ip>:8990`.
- The address reaches the workflows at deploy time. `SENTIEON_LICENSE` from `.env` (or from the gitignored `.env.srce` for SRCE, which overrides it) is passed by `make deploy-*` as `--sentieon-server`. Then [`pipeline_deploy.py`](../smaht-pipeline-utils/pipeline_utils/pipeline_deploy.py) replaces the `LICENSEID` placeholder in every Sentieon CWL with that value before uploading it to S3.

Setup (account-specific values are kept out of this public repo; see the per-account config described in [scripts/sentieon/README.md](../scripts/sentieon/README.md)):

| Setting | Value |
|---|---|
| Private IP | `<private-ip>` |
| Port | `8990` |
| Subnet | `<subnet-id>` |
| Security group | `<sg-id>` (shared with the workflow instances) |
| AMI | `<golden-ami-prefix>-<YYYY-MM-DD>` (shared by IT, rotates monthly) |
| Sentieon install | `/opt/sentieon/sentieon-genomics-202503.04` |
| License file | `/opt/sentieon/license/<name>.lic` |
| Log | `/var/log/sentieon/licsrvr.log` |

> **The license is bound to the server's private IP.** Sentieon issues the `.lic` file for a specific IP address. When rebuilding on a new AMI, either reuse the same private IP (see [step 1](#1-launch-the-instance)), or request a new license from Sentieon, update `SENTIEON_LICENSE` in `.env` (`.env.srce` for SRCE) and redeploy ([step 8](#8-point-the-pipelines-at-the-server)).

> **Rebuilding on a new monthly AMI?** Use the automated rebuild in [scripts/sentieon/](../scripts/sentieon/README.md). It performs the steps below. This page explains them and covers a manual setup.

## 1. Launch the instance

Find the latest golden AMI shared with the account:

```bash
aws ec2 describe-images --executable-users self \
  --filters "Name=name,Values=<golden-ami-prefix>-*" \
  --query 'sort_by(Images,&CreationDate)[-1].[ImageId,Name]' --output text
```

Launch it with:

- **Subnet:** the same subnet as before (see the table above).
- **Private IP:** set it explicitly to the IP the license was issued for (`<private-ip>`). The address must be free, so terminate the old instance first, or move its network interface to the new instance.
- **Security group:** `<sg-id>`.
- **Instance type:** a small type is enough; `licsrvr` uses only a few MB of memory. <!-- TODO: fill in the instance type in use -->
- **Access:** through SSM Session Manager.

## 2. Security group rules

The license server and the workflow instances share `<sg-id>`. The SG needs both of these rules, each referring to the SG itself:

| Direction | Protocol / port | Source / destination |
|---|---|---|
| Outbound | TCP 8990 | `<sg-id>` |
| Inbound | TCP 8990 | `<sg-id>` |

```bash
SG=<sg-id>
aws ec2 authorize-security-group-egress --group-id $SG \
  --ip-permissions "IpProtocol=tcp,FromPort=8990,ToPort=8990,UserIdGroupPairs=[{GroupId=$SG}]"
aws ec2 authorize-security-group-ingress --group-id $SG \
  --ip-permissions "IpProtocol=tcp,FromPort=8990,ToPort=8990,UserIdGroupPairs=[{GroupId=$SG}]"
```

These rules already exist on the current SG. Only add them when using a new SG. Whatever SG the Tibanna workflow instances use must be covered by these rules.

## 3. Install Sentieon

As root, unpack the Sentieon release under `/opt/sentieon/`:

```bash
sudo mkdir -p /opt/sentieon/license /var/log/sentieon
sudo tar -xzf sentieon-genomics-202503.04.tar.gz -C /opt/sentieon/
```

## 4. Install the license file

```bash
sudo cp <name>.lic /opt/sentieon/license/
sudo chown root:root /opt/sentieon/license/<name>.lic
sudo chmod 644 /opt/sentieon/license/<name>.lic
sudo restorecon -Rv /opt/sentieon    # resets SELinux labels on copied files
```

If `licsrvr` logs `Failed to stat file ... Permission denied` even when started as root, the cause is usually file permissions or SELinux labels. The `chmod` and `restorecon` above fix both.

## 5. Start licsrvr at boot

Create `/etc/systemd/system/sentieon-licsrvr.service`:

<!-- TODO: compare with how the current server starts licsrvr and align this unit -->

```ini
[Unit]
Description=Sentieon license server
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
ExecStart=/opt/sentieon/sentieon-genomics-202503.04/libexec/licsrvr --start -l /var/log/sentieon/licsrvr.log /opt/sentieon/license/<name>.lic
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now sentieon-licsrvr
```

## 6. Open port 8990 in the host firewall (nftables)

**This is the step that is easy to miss.** The hardened image ships an `nftables` ruleset whose `input` chain has `policy drop` and accepts new connections only on port 22. `licsrvr` still works for local clients (loopback is allowed), so a local `licclnt ping` succeeds while remote clients silently time out. Reachability Analyzer can't see this firewall, so it reports the path as reachable. `firewall-cmd` isn't installed on the image; edit `nftables` directly.

Open the port immediately (lost on reboot):

```bash
sudo nft add rule inet filter input tcp dport 8990 accept
```

Make it persistent. The ruleset loaded at boot is `/etc/nftables/nftables.rules`:

```bash
sudo cp -p /etc/nftables/nftables.rules /etc/nftables/nftables.rules.bak
sudo grep -n "dport 22" /etc/nftables/nftables.rules     # find the SSH rule
sudo sed -i '<line>a\                tcp dport 8990 accept' /etc/nftables/nftables.rules
sudo nft -c -f /etc/nftables/nftables.rules && echo "syntax OK"   # check only, changes nothing
```

Replace `<line>` with the line number of the first `tcp dport 22 accept` inside `chain input`.

Notes:

- `sudo nft list ruleset` shows the rules several times over, because the image loads the ruleset more than once. That's harmless, so `tcp dport 8990 accept` may show up more than once too.
- A new golden AMI may ship a different `nftables.rules`, so redo this step on every rebuild.

## 7. Verify

**On the license server:**

```bash
ps aux | grep [l]icsrvr
sudo ss -tlnp | grep 8990        # must show <private-ip>:8990, not 127.0.0.1:8990
sudo nft list ruleset | grep 8990
/opt/sentieon/sentieon-genomics-202503.04/bin/sentieon licclnt ping -s <private-ip>:8990 && echo "server OK"
sudo tail -20 /var/log/sentieon/licsrvr.log    # last entry should be "Start serving on <private-ip>:8990"
```

`sentieon` isn't on the `PATH`, so call it by its full path.

**From a test EC2 in the same VPC with `<sg-id>`:**

```bash
# TCP reachability
timeout 3 bash -c '</dev/tcp/<private-ip>/8990' && echo open || echo closed/filtered

# License handshake, using the same image the workflows run
ACCOUNT=<aws-account-id>; REGION=us-east-1
aws ecr get-login-password --region $REGION | \
  docker login --username AWS --password-stdin $ACCOUNT.dkr.ecr.$REGION.amazonaws.com
docker run --rm $ACCOUNT.dkr.ecr.$REGION.amazonaws.com/sentieon:<VERSION> \
  sentieon licclnt ping -s <private-ip>:8990 && echo "license OK"
```

The raw TCP test makes the server log `Failed handshake with <client-ip>`. That's expected, because the test connects without speaking the license protocol, and the entry confirms the traffic reached `licsrvr`.

**Reboot test:** reboot the license server and repeat the server-side checks. `licsrvr` should be running again and the 8990 rule should still be present.

**Optional AWS-side check:** run VPC Reachability Analyzer from the test instance to the license server on TCP 8990. `AVAILABILITY_ZONE_CROSSED` is informational, not an error.

## 8. Point the pipelines at the server

Set the address in `.env` (`.env.srce` for SRCE) and deploy (deploying is account-scoped, so coordinate first):

```bash
SENTIEON_LICENSE=<private-ip>:8990
make deploy-all
```

Check that the deployed CWLs contain the address:

```bash
aws s3 cp s3://<WFL_BUCKET>/sentieon-pipelines/<VERSION>/sentieon_ReadWriter.cwl - | grep -A1 SENTIEON_LICENSE
```

## Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| Client connection **times out** | Host firewall (`nftables`), SG or NACL | `sudo nft list ruleset \| grep 8990` on the server; Reachability Analyzer |
| **Connection refused** | `licsrvr` not running, or listening on 127.0.0.1 | `ps`, `ss -tlnp \| grep 8990`, the log |
| Analyzer: `ENI_SG_RULES_MISMATCH`, `egress` | Outbound TCP 8990 rule missing on the client's SG | [Step 2](#2-security-group-rules) |
| Analyzer: `ENI_SG_RULES_MISMATCH`, `ingress` | Inbound TCP 8990 rule missing on the server's SG | [Step 2](#2-security-group-rules) |
| Log: `Failed to stat file ... Permission denied` | License file mode or SELinux label | [Step 4](#4-install-the-license-file) |
| TCP works but `licclnt ping` fails | License not valid for this server, e.g. issued for a different IP | Server log; contact Sentieon |
| CWL in S3 still contains `LICENSEID` | `SENTIEON_LICENSE` was empty at deploy time | [Step 8](#8-point-the-pipelines-at-the-server) |
