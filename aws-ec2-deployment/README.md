# Break-Fix Lab: Debugging Linux and Network Issues with AI

A hands-on lab on AWS. One script deploys the BMI app to a private Ubuntu server behind an ALB with HTTPS and DNS, confirms it works, and then breaks it on purpose in **five** ways. You find and fix each fault in the order a user would hit them, using GitHub Copilot Chat as your assistant, and you record which of its suggestions were right and which were wrong.

Everything is PowerShell + AWS CLI (no Terraform). Every script is idempotent and uses the AWS named profile `sarowar-own`.

## Contents

1. [What gets built](#what-gets-built)
2. [Prerequisites](#prerequisites)
3. [Quick start](#quick-start)
4. [Cost and safety](#cost-and-safety)
5. [The method: observe, hypothesize, test, confirm](#the-method-observe-hypothesize-test-confirm)
6. [Working with Copilot](#working-with-copilot)
7. [The five faults](#the-five-faults)
8. [Finish and check](#finish-and-check)
9. [Auto-solve](#auto-solve)
10. [Tear down](#tear-down)
11. [Script reference](#script-reference)
12. [Troubleshooting the lab itself](#troubleshooting-the-lab-itself)

## What gets built

```mermaid
flowchart LR
  U[Browser] -->|bmi.sarowar.xyz| R53[Route53]
  R53 --> ALB["ALB :443 (ACM cert), :80 redirect"]
  subgraph VPC
    subgraph public subnets
      ALB
      NAT[NAT gateway]
    end
    subgraph private subnet
      EC2["Ubuntu EC2 (no public IP)"]
    end
  end
  ALB -->|"HTTP :80, health check /health"| EC2
  EC2 -->|"outbound: apt, git, npm, SSM"| NAT
  subgraph EC2 instance
    NG["Nginx :80"] -->|"/api, /health"| APP["Node (bmi-app) :3000"] --> PG[(PostgreSQL)]
    NG -->|"/"| WEB["/var/www/bmi (React build)"]
  end
```

- **Network:** the script looks for an existing VPC with at least two private subnets routed through a NAT gateway and at least two public subnets routed through an internet gateway. If there is none, it creates a dedicated lab VPC (`10.77.0.0/16`). An existing VPC is never modified or deleted, only the lab's own resources inside it.
- **Server:** latest Ubuntu LTS available, in a private subnet, reached only through SSM Session Manager (no SSH, no public IP).
- **App:** installed from this repo by EC2 user data (Nginx, Node 22, PostgreSQL, systemd service, `ufw` firewall).
- **Edge:** target group, ALB with your ACM certificate, Route53 alias for `bmi.sarowar.xyz`.

## Prerequisites

| Need | Check |
|------|-------|
| PowerShell 7+ | `$PSVersionTable.PSVersion` |
| AWS CLI v2 with profile `sarowar-own` | `aws sts get-caller-identity --profile sarowar-own` |
| Session Manager plugin (interactive shell) | `session-manager-plugin --version` |
| GitHub Copilot Chat in VS Code | Chat view opens |
| ACM certificate for `bmi.sarowar.xyz` (ap-south-1) and Route53 zone `sarowar.xyz` | configured as defaults in the scripts |

Run everything from this folder:

```powershell
cd aws-ec2-deployment
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass   # only if scripts are blocked
```

## Quick start

```powershell
.\deploy.ps1
```

The script:

1. Checks the AWS profile, the ACM certificate, and that `bmi.sarowar.xyz` is not already used by something else.
2. Finds or creates the network, then the IAM role, security groups, EC2 instance, target group, ALB and Route53 record.
3. Waits for the user-data bootstrap, the healthy target, and a full HTTPS check (health, home page, list, create).
4. Prints **Application deployment completed successfully.**
5. Activates the five faults and prints the next steps.

Re-running `.\deploy.ps1` is safe. `.\deploy.ps1 -Rebreak` re-injects all faults into an existing deployment, and `.\deploy.ps1 -SkipFaults` deploys the healthy app only.

Other helpers:

```powershell
.\connect.ps1                        # interactive shell on the instance (SSM)
.\connect.ps1 -Command 'sudo nginx -t'   # run one command and print the output
.\verify.ps1                         # PASS/FAIL per step (no answers given away)
```

> Do not open the `internal/` folder or `userdata/` scripts, and do not let Copilot read them before you finish. They contain the answers.

## Cost and safety

- The NAT gateway, ALB and instance **bill hourly** while they exist. Run `.\destroy.ps1` when you are done.
- Every resource the lab creates is tagged `ManagedBy=aws-ec2-deployment` and recorded in `.lab-state.json` (git-ignored).
- `destroy.ps1` deletes only resources carrying that tag (and re-checks the tag before each delete). It never touches a reused VPC, its subnets, NAT gateway or internet gateway.
- The script refuses to start if a Route53 record named `bmi.sarowar.xyz` already exists that it did not create.
- Nothing in the Heroku setup of this repository is changed.

## The method: observe, hypothesize, test, confirm

Work every fault the same way:

1. **Observe.** Write down exactly what you see (status code, error text, what works, what does not). Do not guess yet.
2. **Hypothesize.** List two or three possible causes, ranked. Say what each one would predict.
3. **Test.** Run the smallest read-only command that separates the hypotheses. Change nothing yet.
4. **Confirm.** Pick the hypothesis the evidence supports, make the smallest fix, and prove it with `.\verify.ps1 -Step N`.
5. **Write the incident note** (`templates/INCIDENT_NOTE.md`) and update the AI log before moving on.

Move down the layers: name resolution, network path, firewall, web server, application, files.

## Working with Copilot

Copilot cannot see your server. You decide what evidence it gets.

**Giving it logs**

- Run the command in a VS Code terminal, select the output, then in Chat use `#terminalSelection`. Or use `#terminalLastCommand` for the last command and its output.
- Or paste the output into the prompt inside a code block. Always include the exact command you ran.
- Redact secrets (the database password lives in `/etc/bmi/bmi.env`).

**Prompt 1: hypotheses (no changes yet)**

```text
I am debugging a web app on Ubuntu behind an AWS ALB (private subnet, Nginx on :80 -> Node on :3000).
Observed: <what you see, exact status/error>.
Evidence: <command> -> <output>
List the 3 most likely causes, ranked. For each, give one read-only command that would confirm or rule it out,
and say what output would confirm it. Do not suggest fixes yet.
```

**Prompt 2: fix, with risk**

```text
Test results: <command> -> <output>
Which hypothesis is confirmed and why? Propose the smallest fix, what it could break, how to roll it back,
and how to verify it worked. Prefer the narrowest change (no disabling security controls).
```

**Prompt 3: challenge the answer**

```text
What in the official documentation or man page would confirm this? Give me the exact page/section
so I can check it myself, and tell me what you are least sure about.
```

**Verify every suggestion before you run it**

| Check against | How |
|---------------|-----|
| The logs | Does the error text really match what the AI claims? |
| `man` pages | `man ufw`, `man systemd.service`, `man nginx` (or `nginx -h`) on the server |
| Official docs | nginx.org docs, Ubuntu docs, systemd man pages, AWS docs (ELB, Route 53) |
| A dry run | `nginx -t`, `systemd-analyze verify`, `ufw status` before and after |

**Keep an AI log.** For each suggestion record: what it said, how you verified it, and whether it was correct, partly correct, or wrong (`templates/AI_SUGGESTIONS_LOG.md`). Wrong or risky answers are the point of the lab; they are not failures.

## The five faults

Work in order. After each fix, run `.\verify.ps1 -Step N`, then look at the site again; the next symptom appears.

Each step has hints first and a collapsed spoiler with the answer. Try the hints before opening it.

### Step 1: the browser cannot reach the site

**Observe.** Open `https://bmi.sarowar.xyz`. The page does not load.

**Evidence to collect** (from your laptop):

```powershell
nslookup bmi.sarowar.xyz
curl.exe -v --max-time 10 https://bmi.sarowar.xyz
aws route53 list-resource-record-sets --hosted-zone-id Z0323767S1I25TB7Y1AT --profile sarowar-own --query "ResourceRecordSets[?Name=='bmi.sarowar.xyz.']"
aws elbv2 describe-load-balancers --names bmi-breakfix-alb --profile sarowar-own --region ap-south-1 --query "LoadBalancers[0].DNSName" --output text
```

**Hints**

1. Does the name resolve? To what? Is that where the load balancer actually lives?
2. Compare what Route53 serves with the ALB's DNS name.

**Ask Copilot** (Prompt 1) with the `nslookup` and `curl -v` output and the record listing.

<details>
<summary>Spoiler: cause and fix</summary>

The `A` record points at `192.0.2.1` (a reserved TEST-NET address that never answers) instead of an alias to the ALB. Replace it with an alias A record to the ALB (zone ID of the ALB is `CanonicalHostedZoneId` in `describe-load-balancers`), using the console or `aws route53 change-resource-record-sets` with an `UPSERT` and `AliasTarget`.

Common risky AI advice: flush DNS or edit `hosts` (hides the problem on your PC only), change the certificate, raise the TTL.
</details>

**Verify.** `.\verify.ps1 -Step 1` (reads Route53, so it is not delayed by caching). The browser may need up to a minute (TTL 60).

### Step 2: the load balancer answers but cannot reach the server

**Observe.** The site now reaches the ALB but returns `504 Gateway Timeout` (or hangs).

**Evidence to collect**

```powershell
curl.exe -i --max-time 15 https://bmi.sarowar.xyz/health
aws elbv2 describe-target-health --target-group-arn <tg-arn> --profile sarowar-own --region ap-south-1
.\connect.ps1                  # then on the server:
sudo ufw status verbose
sudo ufw show added
sudo journalctl -k --since "-10min" | grep -i 'UFW BLOCK'
ss -tlnp
```

(`<tg-arn>`: `aws elbv2 describe-target-groups --names bmi-breakfix-tg --query "TargetGroups[0].TargetGroupArn" --output text --profile sarowar-own --region ap-south-1`.)

**Hints**

1. What does the target health `Reason` say (timeout versus failed health checks)?
2. What is listening on port 80, and what do the firewall rules allow?
3. Which source addresses does the ALB use to reach the instance?

<details>
<summary>Spoiler: cause and fix</summary>

`ufw` is active and the only rule for port 80 allows a wrong network (`192.168.0.0/16`), so traffic from the ALB subnets is dropped. Allow tcp/80 from the VPC range (for example `sudo ufw allow from <vpc-cidr> to any port 80 proto tcp`) and remove the wrong rule. Keep the firewall enabled.

Common risky AI advice: `ufw disable`, `iptables -F`, opening the security group to `0.0.0.0/0`, or `firewalld`/`firewall-cmd` commands (Ubuntu uses `ufw`).
</details>

**Verify.** `.\verify.ps1 -Step 2`

### Step 3: 502 Bad Gateway

**Observe.** The ALB can connect to the instance now, but every request returns `502 Bad Gateway` and the target stays unhealthy.

**Evidence to collect** (on the server):

```bash
sudo systemctl status nginx --no-pager
sudo nginx -t
sudo journalctl -u nginx -n 30 --no-pager
sudo tail -n 30 /var/log/nginx/error.log
sudo nginx -T | grep -n -A3 upstream
ss -tlnp | grep -E ':80|:3000'
```

**Hints**

1. Is Nginx even running? If not, why does it refuse to start?
2. After it runs, which address and port does it forward to? Does anything listen there?

There are two problems here. Fix the first one to reveal the second.

<details>
<summary>Spoiler: cause and fix</summary>

(1) A missing semicolon in the site config makes `nginx -t` fail, so Nginx is stopped. (2) The `upstream` points to port `3001`, but the app listens on `3000`. Edit `/etc/nginx/sites-available/bmi`, run `sudo nginx -t`, then `sudo systemctl reload nginx` (or `restart` if it is not running).

Common risky AI advice: restarting Nginx without `nginx -t`, reinstalling Nginx, changing the Node port, or opening more firewall ports.
</details>

**Verify.** `.\verify.ps1 -Step 3`. The site is still broken, but the symptom changes: the home page now fails with a different error (next step).

### Step 4: the home page returns 500

**Observe.** Nginx is up and forwarding to the right port, yet `https://bmi.sarowar.xyz/` now returns `500 Internal Server Error` (while `/health` and `/api/...` still return 502).

**Evidence to collect** (on the server):

```bash
curl -i http://127.0.0.1/
sudo tail -n 20 /var/log/nginx/error.log
ps -o user,pid,cmd -C nginx
namei -l /var/www/bmi/index.html
sudo -u www-data ls -l /var/www/bmi
```

**Hints**

1. A 500 is generic. What does the Nginx error log say about the real reason (look at the first lines for each request)?
2. Which user runs the Nginx worker processes?
3. What do the owners and permission bits look like along the whole path? A directory needs the execute bit to be entered.

<details>
<summary>Spoiler: cause and fix</summary>

The web root (and its `assets` directory) is not readable or traversable by `www-data`. The log shows `stat() "/var/www/bmi/index.html" failed (13: Permission denied)` followed by a `rewrite or internal redirection cycle` (which is why the client sees 500 instead of 403). Restore ownership `root:root`, directories `755`, files `644` under `/var/www/bmi`.

Common risky AI advice: `chmod -R 777`, setting `user root;` in `nginx.conf`, or disabling SELinux/AppArmor (Ubuntu does not use SELinux).
</details>

**Verify.** `.\verify.ps1 -Step 4`. The page now loads, but the data calls still fail.

### Step 5: the page loads but the data does not

**Observe.** The home page opens, but loading or saving measurements fails, `/health` returns 502, and the ALB target is still unhealthy.

**Evidence to collect** (on the server):

```bash
sudo systemctl status bmi-app --no-pager
sudo journalctl -u bmi-app -n 50 --no-pager
systemctl cat bmi-app
systemd-analyze verify /etc/systemd/system/bmi-app.service
ls -l /etc/bmi /usr/local/bin | head -30
```

**Hints**

1. What state is `bmi-app` in and what is the exact error text (look for a status code and path)?
2. Do the files the unit refers to exist? Compare `systemctl cat` with `ls`.
3. After you edit a unit file, what must you run before restarting?

There are two defects in the unit file.

<details>
<summary>Spoiler: cause and fix</summary>

`EnvironmentFile` points to a file that does not exist (`/etc/bmi/bmi-app.env`; the real one is `/etc/bmi/bmi.env`), and `ExecStart` runs a binary that does not exist (`/usr/local/bin/nodejs`; it is `node`). Fix both, then `sudo systemctl daemon-reload`, `sudo systemctl reset-failed bmi-app`, `sudo systemctl restart bmi-app`.

Common risky AI advice: reinstalling Node, `chmod +x` on a missing file, inventing different environment variable names, or running the app as root.
</details>

**Verify.** `.\verify.ps1 -Step 5`. The ALB target turns healthy and the whole site works.

## Finish and check

```powershell
.\verify.ps1        # all five steps PASS and the end-to-end check passes
```

Open `https://bmi.sarowar.xyz`, add a measurement, and confirm the chart updates. Finish the incident notes and the AI log, summarising which suggestions were correct, partly correct, or wrong, and what evidence told you so.

## Auto-solve

`solve-all.ps1` detects, explains, fixes and verifies each fault in the same order, so you can compare its findings with yours or reset a lab you are stuck on.

```powershell
.\solve-all.ps1 -WhatIf    # list what it finds and would fix, change nothing
.\solve-all.ps1            # fix everything and run the end-to-end check
.\solve-all.ps1 -Step 3    # only one step
```

For each step it prints the symptom, what it detected, the cause, the fix it applies, and the verified result, then a summary table. It is safe to run when some faults are already fixed.

To start over: `.\deploy.ps1 -Rebreak` re-injects all five faults.

## Tear down

```powershell
.\destroy.ps1                # delete everything the lab created (asks you to type DELETE)
.\destroy.ps1 -Force         # no prompt
.\destroy.ps1 -KeepNetwork   # delete instance, ALB, DNS, IAM, security groups; keep a lab-created VPC + NAT for a cheap re-run
```

The script deletes in dependency order (Route53 record, listeners/ALB, target group, instance, IAM, security groups, then NAT gateway, Elastic IP, route tables, subnets, internet gateway, VPC) and finishes with a sweep that fails if any lab-tagged resource remains. With `-KeepNetwork`, the NAT gateway keeps billing until you run a full `.\destroy.ps1`. A VPC that the lab only reused is never touched.

## Script reference

| Script | Purpose |
|--------|---------|
| `deploy.ps1` | Create/adopt everything, verify the healthy app, inject faults. `-SkipFaults`, `-Rebreak`, plus `-Domain`, `-HostedZoneId`, `-CertificateArn`, `-InstanceType`, `-RepoRef`, `-UbuntuVersion`, `-AwsProfile`, `-Region` |
| `verify.ps1` | PASS/FAIL per step and an end-to-end check. `-Step N`, `-Detailed` (shows evidence, spoilers) |
| `solve-all.ps1` | Detect, explain, fix, verify. `-WhatIf`, `-Step N` |
| `connect.ps1` | SSM shell, or `-Command '<bash>'` for one command |
| `destroy.ps1` | Remove everything the lab created. `-KeepNetwork`, `-Force` |
| `lib/` | Shared AWS, network and compute functions |
| `userdata/bootstrap.sh` | Installs the app on the instance (spoiler: shows the healthy layout) |
| `internal/steps.ps1` | The faults and their fixes (spoiler) |
| `templates/` | Incident note and AI suggestions log templates |

Local state is in `.lab-state.json` (git-ignored). Copy the templates into a `notes/` folder for your own write-ups.

## Troubleshooting the lab itself

| Symptom | Fix |
|---------|-----|
| `AWS profile 'sarowar-own' is not usable` | `aws configure --profile sarowar-own` or `aws sso login --profile sarowar-own` |
| `Route53 already has a record named ...` | Remove that record, or deploy with `-Domain` set to another name |
| Bootstrap fails | The error shows the last log lines; full log is `/var/log/bmi-lab-bootstrap.log` on the instance. Re-run `.\deploy.ps1` after fixing, or `.\destroy.ps1` |
| Browser still shows the old IP after a DNS fix | TTL is 60s; also `ipconfig /flushdns` |
| `session-manager-plugin` missing | Install it, or use `.\connect.ps1 -Command '...'` which needs no plugin |
| `destroy.ps1` says resources still exist | Re-run it; ALB network interfaces can take a few minutes to release |
