# StrongBox

StrongBox is a Bash-first distributed secrets-manager engine for the HNG DevOps Stage 8 task. It includes the required repo layout, server entrypoint, audit verifier, helper libraries, Docker Compose topology, and integration test harness.

## Run Locally

The nodes sign their messages to each other with a shared key, so create one first:

```bash
echo "STRONGBOX_CLUSTER_KEY=$(openssl rand -hex 32)" >> .env
docker compose up --build
curl http://localhost:8081/v1/sys/health
```

Initialize once:

```bash
INIT=$(curl -s -X POST http://localhost:8081/v1/sys/init)
ROOT=$(printf '%s' "$INIT" | sed -n 's/.*"root_token":"\([^"]*\)".*/\1/p')
```

Unseal with two of the returned shares:

```bash
curl -s -X POST http://localhost:8081/v1/sys/unseal -d '{"share":"SHARE_1"}'
curl -s -X POST http://localhost:8081/v1/sys/unseal -d '{"share":"SHARE_2"}'
```

Write and read a versioned secret:

```bash
curl -s -X PUT http://localhost:8081/v1/secrets/app/db \
  -H "Authorization: Bearer $ROOT" \
  -d '{"data":{"user":"app","password":"secret"}}'

curl -s http://localhost:8081/v1/secrets/app/db \
  -H "Authorization: Bearer $ROOT"
```

Verify audit integrity:

```bash
./bin/strongbox-verify
```

Run integration tests:

```bash
./test/integration/run.sh
```

## Public URL

Set this before final submission: `http://YOUR_VPS_IP:8080` or your TLS domain.

## Ubuntu 24.04 VPS Deployment

Copy the archive to the VPS, unpack it, install Docker, start the stack, then run the smoke test:

```bash
tar -xzf strongbox-test.tar.gz
cd strongbox-test
sudo bash scripts/bootstrap-ubuntu-24.04.sh
bash scripts/start-vps.sh
BASE_URL=http://localhost:8081 bash scripts/smoke-vps.sh
```

Open the firewall if needed:

```bash
sudo ufw allow 22/tcp
sudo ufw allow 8080/tcp
sudo ufw allow 8081/tcp
sudo ufw allow 8082/tcp
sudo ufw allow 8083/tcp
```

After smoke testing, use nginx on `:8080` as the public cluster endpoint. The individual node ports `8081`, `8082`, and `8083` are useful for grading scenarios that intentionally kill or partition nodes.

## Election Protocol

Each node keeps a term number, a role, its vote and the current leader. The logic is in `lib/consensus.sh`.

- **Electing:** a node that hears nothing from a leader for 10 to 15 seconds starts a new term and asks for votes. It needs a majority, and each node votes once per term. Nodes that heard from a leader in the last 7 seconds refuse to vote. After a tied vote, nodes try again 5 to 10 seconds later.
- **Writing:** the leader makes the change, sends its data to the other nodes, and reports success only once a majority have stored it. Without a majority it answers `503 {"error":"no quorum"}`. Followers answer `503 {"error":"not leader"}` and name the leader; nginx on port 8080 finds the leader for you.
- **Keeping data:** nodes only vote for a candidate whose data is at least as new as theirs, so a new leader has every write that was reported as successful.
- **Partitions:** in a 2-1 split, only the side with two nodes can elect a leader or accept writes. A cut-off leader refuses writes at once and steps down within about 15 seconds.

`test/integration/failover.sh` checks this on a real three-node cluster by cutting off and killing leaders.

## Replication and Restarts

Secrets, tokens, policies, users and the wrapped encryption key are copied to every node. Leases, dynamic logins and audit logs stay on the node that created them.

Data is held in memory, so a restarted node comes back empty. The leader sends it a fresh copy, and it stays sealed until someone enters the unseal shares.

**Known limits**

- If two nodes restart at the same time, the cluster cannot recover by itself.
- The leader sends all its data on every write. That suits a small vault, not a large one.
- Followers can lag by a few seconds, and stop answering reads after 10 seconds without a leader. A revoked token may work on a lagging node for that long.
- Expired database logins are removed only when `strongbox reap` runs.
- Traffic between nodes is signed but not encrypted. Use TLS or a private network.

## Dynamic PostgreSQL Revocation

Reads from `dynamic-postgres/{role}` create a unique login role and return it with a lease. The reaper checks expired leases. If PostgreSQL is reachable, it revokes privileges and drops the role. If PostgreSQL is unreachable, the lease is moved to `revocation_pending` with a retry counter so cleanup is never silently discarded.

## Seal and Unseal

Secrets are encrypted with a key-encryption key (KEK). The KEK is stored only in wrapped form, encrypted with a master key that is split into Shamir shares and never saved. `/v1/sys/unseal` takes one share at a time. At the threshold, the shares rebuild the master key, which opens the KEK. Wrong shares cannot, and are rejected.

While a node is unsealed, the open KEK is in its in-memory data directory. `/v1/sys/seal` deletes it from the node that receives the request.

## Nonce Strategy

Every encryption operation generates a fresh random IV with OpenSSL. The encrypted payload records the IV beside the ciphertext and wrapped per-secret data key. The code keeps the envelope format explicit so the storage layer can be replaced without changing the cryptographic interface.

## Screenshots

- [cluster sealed](screenshots/cluster-sealed.png)
- [unseal flow](screenshots/unseal-flow.png)
- [dynamic postgres](screenshots/dynamic-postgres.png)
- [leader killed](screenshots/leader-killed.png)
- [partition](screenshots/partition.png)
- [audit tampered](screenshots/audit-tampered.png)
- [memory clean](screenshots/memory-clean.png)

## GitHub

Set before submission: `https://github.com/your-org/strongbox`
