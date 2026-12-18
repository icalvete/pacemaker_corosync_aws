# Pacemaker / Corosync cluster on AWS EC2

A two-node Pacemaker / Corosync cluster on AWS EC2, with a virtual IP (VIP)
that moves between nodes, also across availability zones.

Based on [this AWS article](https://aws.amazon.com/blogs/apn/making-application-failover-seamless-by-failing-over-your-private-virtual-ip-across-availability-zones/).

> [!IMPORTANT]
> **Status.** A cluster built with this guide has run in production since
> December 2024. Each section shows **what runs in production** and, where it
> differs, **what is recommended** and why. The recommendations come from
> reviewing that cluster in December 2026 and are **not yet applied** to it.
> Version 2 of the `vip` agent (several route tables, `replace-route`, real
> return codes) is tested with fakes (`tests/`), not yet on a real cluster. Be
> careful in production.

## How it works

- The VIP is an **overlay IP**: an address **outside the VPC CIDR** (for
  example 10.1.1.10 in a 10.0.0.0/16 VPC). No ENI owns it.
- The `vip` agent points a `/32` route for it at the primary ENI of the active
  node, in **every route table you give it**, and adds the IP to the node's
  interface.
- When the VIP moves, the other node runs `replace-route` in each table, so
  traffic goes to it from then on.
- Both nodes need **source/destination check disabled**, or EC2 drops packets
  addressed to an IP that is not theirs.

> [!WARNING]
> **Put the route in every route table of every subnet that sends traffic to
> the VIP.** Usually that means the public table and all the private ones. If a
> table lacks the route, its traffic to the VIP follows `0.0.0.0/0`. From a
> private subnet that is the NAT gateway, so it still arrives, but you pay NAT
> data processing for every byte and the receiver sees the NAT's IP instead of
> the sender's. This is easy to miss, because everything seems to work.

> [!NOTE]
> A VPC peering connection only routes the peer VPC's CIDR. Clients in a peered
> VPC cannot reach the overlay IP; they need a node's real IP.

## Cost: keep the VIP traffic off the NAT gateway

### Why it costs

The overlay IP is outside the VPC CIDR, so the VPC's `local` route does not
cover it. A subnet reaches it straight only if its route table has the `/32`
route. Without it, the packet follows `0.0.0.0/0`:

- **Private subnet:** it goes to the NAT gateway, which forwards it to the
  active node. It works, but AWS charges NAT data processing for every byte:
  0.045 $/GB in us-east-1, 0.048 $/GB in eu-west-1.
- **Public subnet:** it goes to the internet gateway. With a private overlay
  IP (RFC 1918, like 10.1.1.10) the packet is dropped, and you notice at once
  because nothing arrives.

The private case is the dangerous one: everything works and the bill grows.

> [!CAUTION]
> Take the overlay IP from a private range (RFC 1918) that is not used anywhere
> in your network or your peerings. With an address from a public range, a
> missing route sends the traffic **out to the internet**, to whoever owns that
> address, through the NAT gateway or the internet gateway.

### An example

A cluster that collects logs, and gets about 20 GB a day from servers in
private subnets, with the route only in the public table: about 600 GB a month
through the NAT gateways, about 29 $ a month (about 350 $ a year) at
0.048 $/GB. That was the cluster this guide comes from. It was half of all the
bytes its NAT gateways processed.

The fix costs nothing: routes are free.

### How to spot it

1. **The receiver sees the NAT's IP, not the sender's.** List the private IPs
   of your NAT gateways and look for them among the source IPs on the active
   node (in your service's logs, or with `ss -tn` for TCP):

   ```bash
   aws ec2 describe-nat-gateways --filter Name=state,Values=available \
       --query 'NatGateways[].NatGatewayAddresses[0].PrivateIp' --output text
   ```

2. **Which tables lack the route.** Compare the route tables of the VPC with
   the ones that have the `/32`:

   ```bash
   aws ec2 describe-route-tables --filters Name=vpc-id,Values=vpc-0123456789abcdef0 \
       --query 'RouteTables[].[RouteTableId,length(Routes[?DestinationCidrBlock==`10.1.1.10/32`])]' \
       --output text
   ```

   A table with `0` that belongs to a subnet with clients sends their traffic
   through the NAT gateway, or loses it.

3. **What it costs.** In Cost Explorer, usage type `<region>-NatGateway-Bytes`
   (for example `EU-NatGateway-Bytes`). After the fix, the `BytesOutToDestination`
   metric of the NAT gateways in CloudWatch should drop by roughly the traffic
   of the VIP.

### The fix

Add every missing table to the resource (see section 6):

```bash
pcs resource update vip routing_table=rtb-0aaaaaaaaaaaaaaaa,rtb-0bbbbbbbbbbbbbbbb,rtb-0cccccccccccccccc
```

Pacemaker restarts the VIP (a few seconds), and the agent creates the route in
the new tables. From then on, the source IPs on the receiver are the clients'
real IPs.

> [!WARNING]
> **UDP clients may stay on the NAT gateway.** AWS keeps a UDP flow (same
> source and destination IP and port) on the path it started on. Adding a more
> specific route does not move it; only removing the route it uses does. A
> sender like syslog-ng keeps the same source port for ever, so its flow never
> ends by itself. After adding the routes, check the receiver for packets from
> the NAT gateways' IPs and restart the sender on each client that still uses
> them (`systemctl restart syslog-ng`): it opens a new port, and the new flow
> follows the current route. TCP clients are not affected, as long as they
> reconnect.

### What does not change

- **Traffic between availability zones** (0.01 $/GB each way) is still paid.
  A client in one zone and the active node in another cross zones with or
  without the NAT gateway.
- **The NAT gateway hours** are still paid: the private subnets still need it
  to reach the internet.

## Tested with

Ubuntu 24.04, pacemaker 2.1.6, corosync 3.1.7, pcs 0.11.7,
fence-agents-aws 4.12.1, AWS CLI v2.

Every step below runs on **both nodes** unless it says otherwise. The examples
use the nodes `adam` (10.0.1.10, eu-west-1a) and `eva` (10.0.2.10,
eu-west-1b), and the VIP 10.1.1.10.

## 1. Packages

```bash
apt install pacemaker corosync pcs fence-agents-aws curl
```

The AWS CLI v2, with [the official installer](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html).

## 2. Network

Security group between the nodes:
- UDP 5404-5405 (corosync)
- TCP 2224 (pcsd)

Plus the ports of your service, from its clients.

Disable source/destination check on both instances:

```bash
aws ec2 modify-instance-attribute --instance-id i-0123456789abcdef0 --no-source-dest-check
```

The node names (`adam`, `eva`) must resolve on both nodes, through DNS or
`/etc/hosts`.

## 3. Corosync

### authkey

Run **corosync-keygen** on one node; it writes the key in the right place.
Copy it to the other node.

> [!CAUTION]
> Permissions must be 400.

```bash
root@adam:/etc/corosync# corosync-keygen
Corosync Cluster Engine Authentication key generator.
Gathering 2048 bits for key from /dev/urandom.
Writing corosync key to /etc/corosync/authkey.
```

### /etc/corosync/corosync.conf

```
system {
	allow_knet_handle_fallback: yes
}

totem {
	version: 2
	cluster_name: cicely
	crypto_cipher: none
	crypto_hash: none
	secauth: on
	transport: udpu
	auth: off
}

logging {
	fileline: off
	to_stderr: yes
	to_logfile: yes
	logfile: /var/log/corosync/corosync.log
	to_syslog: yes
	debug: off
	logger_subsys {
		subsys: QUORUM
		debug: off
	}
}

quorum {
	provider: corosync_votequorum
	expected_votes: 2
	two_node: 1
	wait_for_all: 1
}

nodelist {
	node {
		name: adam
		nodeid: 1
		ring0_addr: 10.0.1.10
	}
	node {
		name: eva
		nodeid: 2
		ring0_addr: 10.0.2.10
	}
}
```

> [!NOTE]
> This configuration does not encrypt the cluster traffic
> (`crypto_cipher: none`). To encrypt it, use `transport: knet` with
> `crypto_cipher: aes256` and `crypto_hash: sha256`.

Start everything and check that both nodes are online:

```bash
systemctl enable --now corosync pacemaker pcsd
pcs status
```

Cluster properties, as in production (on one node):

```bash
pcs property set stonith-enabled=true
pcs property set no-quorum-policy=freeze
```

**Recommended:** authenticate pcsd between the nodes. Without it, `pcs status`
shows `Unable to authenticate` for both nodes, and the `pcs` commands that act
on the whole cluster (`pcs cluster stop --all`, for example) fail. Commands on
the local node work. Set the same password for `hacluster` on both nodes, then
run this on one:

```bash
passwd hacluster
pcs host auth adam eva -u hacluster
```

## 4. AWS credentials and permissions

The agent and the fencing call the AWS API as root, with the default
credential chain.

### In production

An IAM user with access keys, set with `aws configure` as root on both nodes
(`/root/.aws/credentials`, region in `/root/.aws/config`), and this policy:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "ec2:CreateRoute",
                "ec2:DeleteRoute"
            ],
            "Resource": "arn:aws:ec2:*:*:route-table/*"
        },
        {
            "Effect": "Allow",
            "Action": [
                "ec2:DescribeInstances",
                "ec2:DescribeInstanceStatus",
                "ec2:StopInstances",
                "ec2:TerminateInstances"
            ],
            "Resource": "*"
        }
    ]
}
```

### Recommended

**An instance profile** (an IAM role attached to both instances), so no keys
live on disk or in the cluster configuration. Version 2 of the agent also
needs `ec2:ReplaceRoute` and `ec2:DescribeRouteTables`. Policy:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "VipRoutes",
            "Effect": "Allow",
            "Action": [
                "ec2:CreateRoute",
                "ec2:ReplaceRoute",
                "ec2:DeleteRoute"
            ],
            "Resource": "arn:aws:ec2:*:*:route-table/*"
        },
        {
            "Sid": "VipDescribe",
            "Effect": "Allow",
            "Action": "ec2:DescribeRouteTables",
            "Resource": "*"
        },
        {
            "Sid": "Fencing",
            "Effect": "Allow",
            "Action": [
                "ec2:DescribeInstances",
                "ec2:DescribeInstanceStatus",
                "ec2:StartInstances",
                "ec2:StopInstances"
            ],
            "Resource": "*"
        }
    ]
}
```

Better still: limit `Resource` to your route tables and your two instances.

> [!IMPORTANT]
> The fencing `reboot` action stops the instance and starts it again, so it
> needs `ec2:StartInstances` too. Without it the node is stopped but the reboot
> counts as failed. `ec2:TerminateInstances` is not needed: do not grant it.

## 5. STONITH (fencing)

Fencing kills a node when the cluster cannot trust it. It is critical to avoid
a split brain. On EC2, `fence_aws` does it through the EC2 API.

### In production

One device per node, with `plug=` and access keys, each one kept on its own
node:

```bash
pcs stonith create aws-fence-adam fence_aws region=eu-west-1 access_key=ACCESS_KEY secret_key=SECRET_KEY plug=i-0123456789abcdef0
pcs stonith create aws-fence-eva fence_aws region=eu-west-1 access_key=ACCESS_KEY secret_key=SECRET_KEY plug=i-0fedcba9876543210
pcs constraint location aws-fence-adam prefers adam=INFINITY
pcs constraint location aws-fence-eva prefers eva=INFINITY
```

> [!CAUTION]
> **This does not fence anything.** On the production cluster, both nodes give:
>
> ```
> # stonith_admin --list adam
> 0 fence devices found
> ```
>
> Pacemaker does not know which node a device can fence. With only `plug=`, it
> asks the device for its targets (`stonith_admin --list-targets aws-fence-adam`).
> `fence_aws` answers with EC2 instance ids, never with the node names, so no
> device matches any node. The only time the cluster had to fence (a node
> rebooted by itself), it failed:
> `reboot of adam failed: origin=eva`.
>
> Two more problems with this setup:
> - The keys are in the cluster configuration, readable by anyone who can run
>   `pcs stonith config`.
> - A `reboot` stops the instance and starts it again. Without
>   `ec2:StartInstances` in the policy, the node stays stopped and the reboot
>   counts as failed.

### Recommended

One device for both nodes, with the map from node name to instance id, and an
instance profile instead of keys (run on one node):

```bash
pcs stonith create aws-fence fence_aws region=eu-west-1 \
    pcmk_host_map="adam:i-0123456789abcdef0;eva:i-0fedcba9876543210" \
    power_timeout=240 pcmk_reboot_timeout=480 pcmk_reboot_retries=4
```

Without an instance profile, add `access_key=` and `secret_key=`.

To fix a cluster built the old way, create the new device first and check it.
Only then delete the old devices: `pcs stonith delete aws-fence-adam` and
`pcs stonith delete aws-fence-eva`. Their location constraints go with them.

Check that the cluster has a device for each node. This only reads, it fences
nothing:

```bash
stonith_admin --list adam
stonith_admin --list eva
```

Each one must answer `aws-fence` and `1 fence devices found`.

> [!CAUTION]
> Until you have fenced a node on purpose, in a maintenance window, there is no
> proof that fencing works: `pcs stonith fence eva`.

## 6. The vip agent

Install `vip` from this repo in `/usr/lib/ocf/resource.d/cicely/vip` on both
nodes:

```bash
mkdir -p /usr/lib/ocf/resource.d/cicely
install -o root -g root -m 0755 vip /usr/lib/ocf/resource.d/cicely/vip
```

> [!CAUTION]
> Pacemaker runs the agent as root. It must not be writable by anyone else.
> In production it was copied by hand and one node ended up with mode 777:
> any local user could change a script that root runs.

### In production

Version 1 of the agent, with one route table (the public one), and the VIP
pinned to `adam`:

```bash
pcs resource create vip ocf:cicely:vip ip=10.1.1.10 routing_table=rtb-0aaaaaaaaaaaaaaaa \
    op monitor interval=10s timeout=20s op start timeout=20s op stop timeout=20s
pcs constraint location vip prefers adam=INFINITY
```

With `prefers adam=INFINITY` and no stickiness, the VIP goes back to `adam`
every time `adam` comes back. So each stop of `adam` cuts the VIP twice: once
when it leaves, once when it returns.

With only the public route table, the private subnets reach the VIP through
their NAT gateway (see the warning in "How it works").

### Recommended

Version 2 of the agent, with **every** route table that must reach the VIP,
longer timeouts (one API call per table), and stickiness instead of a pinned
node:

```bash
pcs resource create vip ocf:cicely:vip ip=10.1.1.10 \
    routing_table=rtb-0aaaaaaaaaaaaaaaa,rtb-0bbbbbbbbbbbbbbbb,rtb-0cccccccccccccccc \
    op monitor interval=10s timeout=20s op start timeout=60s op stop timeout=60s
pcs resource defaults update resource-stickiness=100
```

The stickiness keeps the VIP where it is when the other node comes back.

To move an existing cluster to this, on one node:

```bash
pcs constraint remove location-vip-adam-INFINITY
pcs resource defaults update resource-stickiness=100
pcs resource update vip routing_table=rtb-0aaaaaaaaaaaaaaaa,rtb-0bbbbbbbbbbbbbbbb,rtb-0cccccccccccccccc \
    op start timeout=60s op stop timeout=60s
```

Install version 2 of the agent on both nodes first. Version 1 cannot handle
more than one table. `pcs constraint --full` shows the id of the location
constraint.

Parameters: `ip`, `routing_table` (comma separated), `interface` (default
`ens5`), `region` (default: the instance's region).

To change the route tables later, run `pcs resource update vip routing_table=...`.
Pacemaker restarts the resource, so the VIP is cut for a few seconds.

## 7. needrestart

On Ubuntu, unattended-upgrades updates libraries and needrestart restarts the
services that use them. That includes `pacemaker.service`: the VIP moves to the
other node and, without stickiness, back again. It happens in the morning
window of `apt-daily-upgrade.timer`.

In production this was not set. In three months the VIP moved away and back on
14 different days, always between 06:00 and 06:45 UTC. The syslog shows the
cause: an unattended upgrade of a library, and four seconds later
`Stopping pacemaker.service`.

Keep needrestart away from the cluster services, and restart them by hand in a
window:

```bash
cat > /etc/needrestart/conf.d/50-pacemaker.conf <<'EOF'
# Never restart the cluster services automatically: it moves the VIP.
$nrconf{override_rc}{qr(^pacemaker)} = 0;
$nrconf{override_rc}{qr(^corosync)} = 0;
$nrconf{override_rc}{qr(^pcsd)} = 0;
EOF
```

Upgrading the cluster packages themselves restarts them too. Keep them out of
unattended-upgrades, and upgrade them by hand, in a window, one node at a time:

```bash
cat > /etc/apt/apt.conf.d/51unattended-upgrades-cluster <<'EOF'
// Cluster packages are upgraded by hand, in a window, one node at a time.
Unattended-Upgrade::Package-Blacklist {
    "^(pacemaker|corosync|pcs|crmsh)";
    "^lib(cib|crm|lrmd|pe-|stonithd|pacemaker|corosync|cfg|cmap|cpg|quorum|votequorum|knet|nozzle|qb)";
    "^(fence-agents|resource-agents)";
};
EOF
apt-config dump | grep -A5 Package-Blacklist
```

Check that the expressions match what you have installed, and nothing else:
`dpkg-query -W -f '${Package}\n' | grep -E '<expression>'`.

## 8. Day to day

Move the VIP by hand, and give back control to the cluster:

```bash
pcs resource move vip eva
pcs resource clear vip
```

A move is not free. Stop removes the routes and start creates them again, one
AWS call after another: in production that left a gap of 6 to 8 seconds, and
UDP traffic sent in that gap is lost. During the gap, clients in private
subnets fall back to `0.0.0.0/0` and their UDP flows stay on the NAT gateway
afterwards (see the warning in "The fix"): check the receiver and restart
those senders after every move.

Reboot a node without fencing it: put it in standby first, so its resources
leave cleanly:

```bash
pcs node standby adam
systemctl reboot
# when it is back
pcs node unstandby adam
```

Where the VIP points in each table:

```bash
aws ec2 describe-route-tables \
    --filters Name=route.destination-cidr-block,Values=10.1.1.10/32 \
    --query 'RouteTables[].[RouteTableId,Routes[?DestinationCidrBlock==`10.1.1.10/32`].NetworkInterfaceId|[0]]' \
    --output text
```

All the tables must show the ENI of the node that holds the VIP.

## Tests

```bash
./tests/test_vip.sh
```

They run the agent with fake `aws`, `curl` and `ip`. No AWS, root or cluster
needed.

## Limits

- The monitor only checks that the IP is on the local interface, not that the
  routes point at this node. If someone changes a route by hand, the cluster
  does not notice.
- Stop never fails because of the AWS API: it removes the local IP and leaves
  the routes. A stop that fails makes Pacemaker fence the node, and the next
  start on the other node replaces the routes anyway.
- A move leaves a gap of a few seconds with no route (see section 8).
- AWS says "no route" to `replace-route` with `InvalidParameterValue`
  ("Use CreateRoute instead"), not with `InvalidRoute.NotFound`. The agent
  does not match the text: when replace-route fails, it reads the table and
  creates the route only if there is none.
- `<version>` in the meta-data is the OCF standard version, and pcs only
  accepts 1.0 or 1.1. The agent's own version goes in the `version` attribute
  of `<resource-agent>`.
- [awsvip](https://github.com/ClusterLabs/resource-agents/blob/main/heartbeat/awsvip)
  and [aws-vpc-move-ip](https://github.com/ClusterLabs/resource-agents/blob/main/heartbeat/aws-vpc-move-ip)
  (in Ubuntu's `resource-agents-extra`) did not work when this was set up, in
  2024. They have not been tried again.

## POC

`POC/` keeps the first attempts, which moved an ENI from one instance to the
other: `POC/vip_v0` and `POC/vip_eni`. They are slower (attaching an ENI takes
seconds) and are not used.
