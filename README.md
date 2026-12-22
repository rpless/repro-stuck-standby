# Openbao debugging harness
Originally this repro was meant for diagnosing the issue that was found in [4642](https://github.com/openbao/openbao/issues/4642). It has now evolved into my dumping ground for testing various bugs I've encountered in openbao. Most of the shell scripts in this repro are generated with the help of AI which is known to cause cancer in the state of California.

## #4642: OpenBao stuck-standby repro

This repo contains a minimal docker compose setup to reproduce an issue in openbao. The bash scripts where mostly generated with AI.
In openbao 2.7.1 and up, when the leader restarts or changes it is possible that if a standby fails the initial connection to the leader, then it will stay stuck in that state and not be able to talk to the leader. Its a very rare event, but can happen. This reproduction is admittedly a bit contrived because it prevents network traffic between the two nodes when it kills the current leader.

### Reproducing the issue

You need the following installed:
- docker 
- curl
- jq


First start the cluster:
```sh
> ./scripts/up.sh
// bunch of docker output
waiting for API listeners...
all listeners up
==> reusing elided/repro-stuck-standby/.data/init.json
==> unseal all
waiting for API listeners...
all listeners up
bao1: already unsealed (standby)
bao2: already unsealed (standby)
bao3: already unsealed (active)
==> wait for 1 active + 2 standbys
active=1 standby=2 sealed=0 other=0
==> HA ready
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     standby    false    http://bao3:8200                         https://bao3:8201
bao2     standby    false    http://bao3:8200                         https://bao3:8201
bao3     active     false    http://bao3:8200                         https://bao3:8201
```

At this point you should have a fully functioning cluster. If you need the root token its in .data/init.json.

Next let's try simulate the issue (note that this can be flaky):
```sh
> ./scripts/chaos.sh
==> chaos: partitioned failover
    attempts=6 blackhole=15s sticky_wait=25s
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     standby    false    http://bao3:8200                         https://bao3:8201
bao2     standby    false    http://bao3:8200                         https://bao3:8201
bao3     active     false    http://bao3:8200                         https://bao3:8201

-------- attempt 1/6 --------
    active=bao3 standbys=bao1 bao2
    blackhole bao1 -> bao2 (172.16.136.4):8201
    blackhole bao1 -> bao3 (172.16.136.3):8201
    blackhole bao2 -> bao1 (172.16.136.5):8201
    blackhole bao2 -> bao3 (172.16.136.3):8201
    docker kill bao3
    new active=bao2
    victim=bao1 (still partitioned from bao2)
    holding 15s...
    invalidation errors on bao1: 17
    restoring network on bao1...
    starting bao3
[+] start 2/2
 ✔ Container repro-stuck-standby-postgres-1 Healthy                         0.0s
 ✔ Container repro-stuck-standby-bao3-1     Started                         0.1s
bao3: unsealing...

REPRO (sticky-after-heal): bao1 broken; active=bao2
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     standby    false    -                                        -  <-- empty-leader
bao2     active     false    http://bao2:8200                         https://bao2:8201
bao3     standby    false    http://bao2:8200                         https://bao2:8201
```

In the run from above bao1 is the node in the bad state. If you check docker logs, you should see this log line repeating:
```
2026-11-20T20:20:54.477Z [ERROR] core: failed to begin streaming invalidations: err="failed starting invalidation stream: rpc error: code = Unavailable desc = connection error: desc = \"transport: Error while dialing: remote error: tls: internal error\""
```

The effected instance will 500 on most requests:
```sh
> ROOT=$(cat .data/root_token)
> curl -sS -w '\nhttp=%{http_code}\n' -X GET -H "X-Vault-Token: ${ROOT}" 'http://127.0.0.1:8200/v1/sys/mounts'
{"errors":["local node not active but active cluster node not found"]}

http=500
```

However, the health endpoint claims the node is healthy::
```sh
> curl -sS -X GET 'http://127.0.0.1:8200/v1/sys/health?standbyok=true'
{
    "initialized": true,
    "sealed": false,
    "standby": true,
    "replication_performance_mode": "primary",
    "replication_dr_mode": "disabled",
    "server_time_utc": 1796323915,
    "version": "2.7.3",
    "cluster_name": "vault-cluster-a2bb3044",
    "cluster_id": "5350d06c-a212-3a57-5a1c-d9d337af5143"
}
```

And the leader endpoint on the standby:
```sh
curl -sS -X GET 'http://127.0.0.1:8200/v1/sys/leader'
{
    "ha_enabled": true,
    "is_self": false
}
```

Restarting the pod or running `./scripts/up.sh` fixes the issue. 

## Slow starts
I've noticed that openbao takes longer to unseal a leader as a cluster gains more entities when using postgres storage. It seems to be worse if the openbao node is in a different AZ/datacenter from the postgres instance. This makes sense because the network call (which already takes more time than a file system read) would take longer the further the database was. Like the other issue(s) in this repo this test is contrived. It uses traffic control to artifically inject some latency to demonstrate the issue.

## Reproducing the issue
First startup the cluster:
```sh
> ./scripts/up.sh
==> docker compose up --build
...
# Bunch of docker build junk
...
waiting for API listeners...
all listeners up
==> storage is uninitialized; ignoring stale /Users/rplessner/dev/digitalocean/repro-stuck-standby/.data/init.json
==> init on bao1 (1 share / threshold 1)
wrote /Users/rplessner/dev/digitalocean/repro-stuck-standby/.data/init.json
==> unseal all
waiting for API listeners...
all listeners up
bao1: unsealing...
bao2: unsealing...
bao3: unsealing...
==> wait for 1 active + 2 standbys
active=0 standby=3 sealed=0 other=0
active=1 standby=2 sealed=0 other=0
==> HA ready
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     active     false    http://bao1:8200                         https://bao1:8201
bao2     standby    false    http://bao1:8200                         https://bao1:8201
bao3     standby    false    http://bao1:8200                         https://bao1:8201
```

Next seed the cluster with approles:
```sh
> N=1000 WITH_ENTITIES=1 ./scripts/seed-load.sh
==> enable engines (idempotent) on bao1
==> seeding roles 1..1000 (WITH_KV=0 WITH_ENTITIES=1)
  seeded through role 100
  seeded through role 200
  seeded through role 300
  seeded through role 400
  seeded through role 500
  seeded through role 600
  seeded through role 700
  seeded through role 800
  seeded through role 900
  seeded through role 1000
==> done. Count with: ./scripts/count-load.sh

> ./scripts/count-load.sh
active_node=bao1
approle_roles=1000
acl_policies=1002
identity_entities=1000
kv_prefixes=0
```

Restart the primary node to get a baseline:
```sh
./scripts/measure-post-unseal.sh
==> restart active bao1 (failover measure; log since 2026-12-22T14:45:44Z)
bao1: unsealing...
==> waiting for a node to acquire leadership (up to 300s)
==> new active candidate bao2 (lock at 2026-12-22T14:45:45.451Z); waiting for post-unseal complete
==> metrics (new active after failover)
bao2 role_hint=active
  unsealed=none
  acquired_lock=2026-12-22T14:45:45.451Z
  post_unseal_start=2026-12-22T14:45:45.485Z
  entities_restored=2026-12-22T14:45:46.452Z
  post_unseal_complete=2026-12-22T14:45:46.463Z
  post_unseal_seconds=0.978
  active_recovery_seconds=1.012  (acquired_lock → post_unseal_complete)
==> metrics (restarted node; usually standby path)
bao1 role_hint=restarted
  unsealed=2026-12-22T14:45:47.332Z
  acquired_lock=none
  post_unseal_start=2026-12-22T14:45:47.382Z
  entities_restored=2026-12-22T14:45:47.835Z
  post_unseal_complete=2026-12-22T14:45:47.846Z
  post_unseal_seconds=0.464
  unseal_to_ready_seconds=0.514  (unsealed → post_unseal_complete)
wall_clock_seconds=3
==> final status
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     standby    false    http://bao3:8200                         https://bao3:8201
bao2     standby    false    http://bao3:8200                         https://bao3:8201
bao3     active     false    http://bao3:8200                         https://bao3:8201
```
This step measures how long unseal takes with effectively no network latency because the openbao nodes are on the same machine as the postgres instance.

Next we inject latency between openbao and the postgres instance. We don't need much to demonstrate the issue:

```sh
> DELAY_MS=10 ./scripts/pg-latency.sh on
==> delay 10ms to postgres 172.16.129.2:5432 on bao1 bao2 bao3
done
```

Re-run the unseal test:
```sh
./scripts/measure-post-unseal.sh
==> restart active bao3 (failover measure; log since 2026-12-22T14:53:59Z)
bao3: unsealing...
==> waiting for a node to acquire leadership (up to 300s)
==> new active candidate bao2 (lock at 2026-12-22T14:54:00.430Z); waiting for post-unseal complete
==> metrics (new active after failover)
bao2 role_hint=active
  unsealed=none
  acquired_lock=2026-12-22T14:54:00.430Z
  post_unseal_start=2026-12-22T14:54:00.590Z
  entities_restored=2026-12-22T14:54:37.049Z
  post_unseal_complete=2026-12-22T14:54:37.187Z
  post_unseal_seconds=36.597
  active_recovery_seconds=36.757  (acquired_lock → post_unseal_complete)
==> metrics (restarted node; usually standby path)
bao3 role_hint=restarted
  unsealed=2026-12-22T14:54:02.785Z
  acquired_lock=2026-12-22T14:54:37.825Z
  post_unseal_start=2026-12-22T14:54:37.847Z
  entities_restored=2026-12-22T14:54:38.095Z
  post_unseal_complete=none
wall_clock_seconds=38
./scripts/status.sh
NODE     ROLE       SEALED   LEADER_ADDR                              LEADER_CLUSTER
-------- ---------- -------- ---------------------------------------- ----------------
bao1     standby    false    http://bao3:8200                         https://bao3:8201
bao2     standby    false    http://bao3:8200                         https://bao3:8201
bao3     active     false    http://bao3:8200                         https://bao3:8201
```

With a small amount of latency for each call to postgres the time to unseal increases dramatically. During this time there is no leader so writes (and some reads) fail. 

> Note: Sometimes when running this test the cluster does not immediately recover. You might see status.sh report that the leader_cluster on the standby nodes is empty. Give it a few seconds to catch up and it will come back.
