# OpenBao stuck-standby repro

This repo contains a minimal docker compose setup to reproduce an issue in openbao. The bash scripts where mostly generated with AI.
In openbao 2.7.1 and up, when the leader restarts or changes it is possible that if a standby fails the initial connection to the leader, then it will stay stuck in that state and not be able to talk to the leader. Its a very rare event, but can happen. This reproduction is admittedly a bit contrived because it prevents network traffic between the two nodes when it kills the current leader.

## Reproducing the issue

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
