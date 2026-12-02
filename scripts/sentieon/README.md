# Sentieon license server: automated rebuild

Scripts to rebuild the Sentieon license server on a new hardened RHEL 9 AMI with one command, keeping the same private IP, security group, subnet, VPC and IAM instance profile.

For what the server is and how the pipelines use it, see [docs/sentieon-license-server.md](../../docs/sentieon-license-server.md).

| File | Runs on | Purpose |
|---|---|---|
| `rebuild.sh` | your machine | Finds the newest AMI, swaps the instance, configures and verifies it |
| `configure-instance.sh` | the license server (sent through SSM) | Installs Sentieon and the license, sets up systemd, opens the port in `nftables` |
| `config.example.env` | | Template for the per-account config |

> This folder is public. Keep account IDs, IPs, resource IDs and license content out of committed files. Per-account configs (`*.env`) and license files (`*.lic`) placed here are gitignored for that reason.

## How it works

**The IP stays with the network interface.** The private IP, subnet, VPC and security group belong to the server's primary network interface (ENI), not to the instance. The ENI is marked to survive instance termination. A rebuild terminates the old instance and launches the new one with that same ENI attached, so the new server gets exactly the same IP and security group. The Sentieon license is bound to that IP, so it stays valid.

**What gets deleted.** The old instance and its root volume. Nothing on them is kept: everything the server needs (Sentieon, the license, the systemd unit, the firewall rule) is set up again on the new instance. Nothing else is deleted; the ENI, security group, subnet and instance profile stay as they are. Before it asks for confirmation, the script lists what will be terminated and deleted.

**Checks before anything changes.** The script stops without changing anything if:

- the ENI's IP or security group differs from the config, or the ENI would be deleted with the instance,
- the ENI isn't the instance's primary interface, or the instance has other network interfaces,
- the instance belongs to an Auto Scaling group, or to a CloudFormation stack that isn't named in `ALLOW_CFN_STACK` (see one-time setup step 4),
- a dry run shows that launching the new instance or terminating the old one would be refused (permissions, `iam:PassRole`, tag policies).

Right before terminating, it checks the ENI again. The new instance gets the old one's tags. Its `Name` is `NAME_TAG` from the config plus the AMI's date, e.g. `sentieon-license-server-2026-10-19` for `<prefix>-2026-10-19`.

**Startup script first.** Some images ship a script that IT requires to run once on every new instance. If `STARTUP_SCRIPT` is set in the config, `rebuild.sh` runs that script first, as root through SSM, and shows its output. Only then is the license server set up. If the script fails, the license server is still set up, and the rebuild ends with an error and the command to re-run the script by hand.

**Configuration runs over SSM.** After the new instance is online in SSM (and after the startup script, if any), `rebuild.sh` sends it `configure-instance.sh` (`AWS-RunShellScript`) and shows the output. The instance:

1. downloads and unpacks the Sentieon release,
2. writes the license to `/opt/sentieon/license/` (`root`, mode `600`, SELinux label restored),
3. installs and enables the `sentieon-licsrvr` systemd unit,
4. opens the license port in `nftables`, both live and in the ruleset file loaded at boot (the hardened image drops everything except SSH),
5. starts `licsrvr` and runs `licclnt ping` against the server's IP.

**The license travels inside the SSM command.** `rebuild.sh` reads the local `.lic` file, base64-encodes it and sends it to the instance with the setup script. It's never printed. Be aware of where it ends up, though:

- **SSM Run Command history:** the command's parameters, license included, can be read by anyone in the account allowed to list SSM commands (`aws ssm list-commands`, or Run Command history in the console). You can't delete individual history entries.
- **On the server:** the SSM agent keeps the script it ran under `/var/lib/amazon/ssm/`, readable by root only, until the instance is replaced at the next rebuild.

The license only works on a server with the licensed private IP. This setup was chosen because Secrets Manager and changes to the instance role aren't available.

`rebuild.sh` then runs a separate verification (listening address, firewall rule, unit enabled, `licclnt ping`) and reports PASS or FAIL.

**Downtime:** from terminating the old instance until the new one passes verification, usually several minutes, plus the startup script's runtime. Sentieon jobs that need a license during that time fail, so rebuild when none are running.

## One-time setup (per account)

Run these once in each account, with credentials for that account. The values in `<...>` come from your environment.

### 1. Put the license file in this folder

Copy the license file to `scripts/sentieon/`, under the name you set as `LICENSE_FILENAME` in the config (step 4):

```bash
cp <name>.lic scripts/sentieon/<name>.lic
```

`*.lic` files in this folder are gitignored. Run `git status` once to confirm the file doesn't show up. To use a file stored somewhere else, pass `--license-file <path>` to `rebuild.sh`.

### 2. Keep the ENI when the instance is terminated

Find the current server's primary ENI and set `DeleteOnTermination=false`:

```bash
aws ec2 describe-instances --instance-ids <current-instance-id> \
  --query 'Reservations[0].Instances[0].NetworkInterfaces[?Attachment.DeviceIndex==`0`].[NetworkInterfaceId,Attachment.AttachmentId,PrivateIpAddress]' \
  --output text

aws ec2 modify-network-interface-attribute --network-interface-id <eni-id> \
  --attachment AttachmentId=<attachment-id>,DeleteOnTermination=false

aws ec2 create-tags --resources <eni-id> --tags Key=Name,Value=sentieon-license-server
```

**Don't skip this step.** Without it, terminating the instance deletes the ENI and the IP with it. `rebuild.sh` refuses to run until it's set.

### 3. Permissions for whoever runs the rebuild

`ec2:DescribeImages`, `ec2:DescribeInstances`, `ec2:DescribeInstanceStatus`, `ec2:DescribeNetworkInterfaces`, `ec2:RunInstances`, `ec2:TerminateInstances`, `ec2:CreateTags`, `ec2:ModifyNetworkInterfaceAttribute`, `iam:PassRole` on the instance profile's role, `ssm:SendCommand`, `ssm:GetCommandInvocation` and `ssm:DescribeInstanceInformation`. The instance profile's role needs nothing beyond SSM access (`AmazonSSMManagedInstanceCore`), which it already has if you can open a Session Manager shell on the server.

### 4. Write the config

```bash
cp scripts/sentieon/config.example.env scripts/sentieon/<account>.env
```

Fill in every value. `EXPECTED_PRIVATE_IP` and `EXPECTED_SG` are safety checks: the script stops if the ENI doesn't match them.

**If the current server was created by a CloudFormation stack**, the script refuses to replace it until you set `ALLOW_CFN_STACK` to the stack's name. Only do that if the stack won't be updated again. After the rebuild, the stack lists its instance as deleted, and an update that touches the instance would fail. The stack's other resources, such as the security group and the instance profile, keep working, but must not be deleted with the stack. This only matters for the first rebuild: instances the script launches don't belong to the stack.

**No public IP.** The rebuilt server has no public IP. An IP that AWS assigned automatically is released with the old instance and can't be given to an existing ENI. The server therefore has to reach SSM and the Sentieon download through a NAT gateway or VPC endpoints. The rehearsal launches without a public IP too, so it shows whether that works.

### 5. New account only

The license is bound to the server's private IP. A server in a new account needs its own license from Sentieon, issued for that server's IP. The security groups there also need TCP 8990 out from the workflow instances and in to the license server. See [docs/sentieon-license-server.md](../../docs/sentieon-license-server.md#2-security-group-rules).

## Monthly rebuild

Prerequisites on your machine: the AWS CLI, `python3` and `curl`, credentials for the account, and the license file in `scripts/sentieon/` (one-time setup step 1).

**1. Rehearse on the new AMI.** This launches a throwaway instance in the same subnet and security group, runs the startup script (if set) and the full configuration except starting `licsrvr` (the license only works on the real IP), then terminates it. It also runs the dry-run permission checks of the real rebuild. Like the rebuilt server, it has no public IP. The real server isn't touched.

```bash
scripts/sentieon/rebuild.sh scripts/sentieon/<account>.env --rehearse
```

It ends with `REHEARSAL PASSED`, or fails without having changed anything. A failure here usually means the new image changed something the configuration depends on, such as the `nftables` layout.

**2. Rebuild,** at a time when no Sentieon jobs are running:

```bash
scripts/sentieon/rebuild.sh scripts/sentieon/<account>.env
```

The script shows the current and new AMI, the IP, SG and subnet, and asks for confirmation before terminating anything. It ends with `PASS: license server ... is serving on <ip>:<port>`.

**3. Check from a client** (optional): from an instance in the workflow security group, with the Sentieon release unpacked, run `sentieon-genomics-<version>/bin/sentieon licclnt ping -s <private-ip>:8990 && echo "license OK"`.

### First run

The first rebuild replaces the server that was set up by hand. Its root volume is deleted, so make sure nothing on it is needed besides the Sentieon software. The license comes from your local copy.

`licsrvr` is started exactly as on the hand-built server, but through the new `sentieon-licsrvr` systemd unit. If configuration or verification fails, the new instance already has Sentieon, the license and the firewall rule. Start the server by hand from a Session Manager shell and look into the unit afterwards:

```bash
sudo /opt/sentieon/sentieon-genomics-<version>/libexec/licsrvr --start \
  -l /var/log/sentieon/licsrvr.log /opt/sentieon/license/<name>.lic
```

No pipeline redeploy is needed: the IP doesn't change, so `SENTIEON_LICENSE` and the deployed CWLs stay valid.

### Options

| Option | Effect |
|---|---|
| `--license-file <path>` | Use this license file instead of `scripts/sentieon/$LICENSE_FILENAME` |
| `--ami <ami-id>` | Use this AMI instead of the newest one matching `AMI_NAME_PREFIX` |
| `--rehearse` | Test on a throwaway instance only |
| `--yes` | Skip the confirmation prompt |

### New or renewed license

Replace the `.lic` file in `scripts/sentieon/` and run the rebuild. If the license's port changed, update `LICENSE_PORT` in the config first. To install a new license without replacing the instance, use the current AMI: `rebuild.sh <config> --ami <current-ami-id>`.

## When something goes wrong

| Situation | What to do |
|---|---|
| Rehearsal fails | Nothing was changed. Read the output, adapt `configure-instance.sh` to the new image, and rehearse again. |
| `startup script ... FAILED` | The license server was still set up. Read the script's output above the error. Once the cause is fixed, run the script on the new instance by hand (Session Manager) with the `sudo bash ...` command the error shows. If it fails only under the rebuild but works by hand, it may need an interactive terminal, which SSM Run Command doesn't provide; ask IT. |
| `this AWS call would fail, so nothing was changed` | A dry run was refused. The message names the call and the AWS error. Usually a missing permission (see one-time setup step 3) or a tag policy. |
| Configuration or verification fails after the swap | The script prints a rollback command: `rebuild.sh <config> --ami <previous-ami-id>`. That only helps if the new AMI is the problem; it reinstalls the same way, and IT may no longer share the old AMI. Often quicker: fix the problem on the instance (Session Manager), or start `licsrvr` by hand as shown under [First run](#first-run). |
| `launch FAILED; the ENI is free and unchanged` / the script stopped halfway (old instance gone, no new one) | Fix the cause (e.g. no capacity for `INSTANCE_TYPE`: try another type in the config) and run `rebuild.sh` again. If the ENI isn't attached to anything, it skips the termination step and launches straight away. |
| `ENI would be deleted with the old instance` | One-time setup step 2 is missing. |
| `ENI private IP is ..., expected ...` / `ENI security groups are ...` | The config doesn't match the ENI. Check `ENI_ID` and the expected values. |
| `not the primary interface`, `has 2 network interfaces`, `belongs to Auto Scaling group ...` | The ENI or instance isn't set up the way the script expects. Nothing was changed. Check that `ENI_ID` is the license server's primary interface. |
| `was created by CloudFormation stack ...` | See one-time setup step 4. Set `ALLOW_CFN_STACK` only if the stack won't be updated again. |
| Rehearsal stops at `did not come online in SSM`, or the Sentieon download fails | Without a public IP, the subnet can't reach SSM or the internet. The real rebuild would fail the same way. Ask IT for a NAT gateway or VPC endpoints, or for an Elastic IP on the ENI (it stays with the ENI across rebuilds). |
| `ENI ... changed since the preflight` | Something else changed the ENI while the script waited for confirmation. Nothing was terminated. Find out what, then re-run. |
| `no AMI named ... is shared with this account` | IT hasn't shared an image with this account yet, or `AMI_NAME_PREFIX` is wrong. |
| `licclnt ping ... failed` | Look at `/var/log/sentieon/licsrvr.log` on the server (Session Manager). A license-related error means the license isn't valid for this IP or has expired. |

Server-side commands for a manual check are in [docs/sentieon-license-server.md](../../docs/sentieon-license-server.md#7-verify).
