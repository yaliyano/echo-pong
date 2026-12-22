# Ping-pong app: setup and approach

How to run the app in every supported way, how to check that each one works, and why the deployment is built this way. The application code is unchanged.

- **Set up and check:** [before you start](#before-you-start), then the part you need from the table below
- **Operate:** [release, upgrade, roll back](#release-upgrade-roll-back)
- **Understand:** [how the app shaped the design](#how-the-app-shaped-the-design), [decisions](#decisions), [what was tested](#what-was-tested), [known limits](#known-limits), [in a real cloud](#in-a-real-cloud), [AI usage](#ai-usage)

```
PR / push to main -> CI: secret scan, build amd64 + arm64, scan, smoke test (publishes nothing)
tag vX.Y.Z        -> Release: same checks, then push image + GitHub Release
manual            -> set the tag in k8s/kustomization.yaml, kubectl apply -k k8s
```

Run all commands from the root of the repository.

| | CLI | Server |
|---|---|---|
| Go binary | [Part 1](#part-1-go-binary) | [Part 1](#part-1-go-binary) |
| Docker | [Part 2](#part-2-docker) | [Part 2](#part-2-docker) |
| Kubernetes | not applicable | [Part 3](#part-3-kubernetes) |
| Published release | [Part 4](#part-4-published-release) | [Part 4](#part-4-published-release) |

## Before you start

You need Go 1.24 or newer, Docker, and for Part 3 also Minikube, kubectl and Helm:

```bash
brew install go minikube kubectl helm
```

Create a secret token. Both modes read it from a file, and every part below uses this one. Git ignores the `secrets/` folder.

```bash
mkdir -p secrets
openssl rand -hex 16 > secrets/token
```

In **every terminal** you open, load the token first:

```bash
export SECRET_FILE_PATH="$PWD/secrets/token"
export TOKEN="$(cat secrets/token)"
```

## Part 1: Go binary

### Build

```bash
go build -o main .
```

### CLI

The flags must come before the command (`ping` or `pong`).

```bash
./main --mode=cli --password="$TOKEN" ping
./main --mode=cli --password="$TOKEN" pong
```

**Check:** the first prints `PING → PONG` and `"message": "pong"`. The second prints `PONG → PING` and `"message": "ping"`.

**Check that a wrong password is refused:**

```bash
./main --mode=cli --password=wrong ping
```

It prints `Invalid password`.

### Server

```bash
PORT=8080 ./main --mode=server
```

Wait for `Starting the server` in the log. It takes 10 seconds, and requests fail until then. In a second terminal, load the token again and run:

```bash
curl -i http://localhost:8080/health
curl -i http://localhost:8080/ping
curl -i -H "Authorization: Bearer $TOKEN" http://localhost:8080/ping
curl -i -H "Authorization: Bearer $TOKEN" http://localhost:8080/pong
```

**Check:**

| Request | Expected |
|---|---|
| `/health` | 200, `"status":"healthy"` |
| `/ping` without a token | 401, `Authorization header required` |
| `/ping` with the token | 200, `"message":"pong"` |
| `/pong` with the token | 200, `"message":"ping"` |

You can also open <http://localhost:8080> in a browser to see the API page. Stop the server with `Ctrl+C`.

## Part 2: Docker

### Build

```bash
docker build -t echo-pong:local .
```

### CLI

```bash
docker run --rm -v "$SECRET_FILE_PATH:/token:ro" -e SECRET_FILE_PATH=/token echo-pong:local --mode=cli --password="$TOKEN" ping
```

**Check:** it prints `"message": "pong"`.

### Server

This uses the same restrictions as Kubernetes: a read-only filesystem and no extra privileges.

```bash
docker run -d --name echo-pong-local --read-only --cap-drop ALL -p 8081:8080 -v "$SECRET_FILE_PATH:/token:ro" -e SECRET_FILE_PATH=/token echo-pong:local
```

Wait 10 seconds, then:

```bash
curl -i http://localhost:8081/health
curl -i http://localhost:8081/ping
curl -i -H "Authorization: Bearer $TOKEN" http://localhost:8081/ping
```

**Check:** 200, then 401, then 200.

**Check that it doesn't run as root:**

```bash
docker inspect -f '{{.Config.User}}' echo-pong-local
```

It prints `65532:65532`. If something fails, look at `docker logs echo-pong-local`.

### Clean up

```bash
docker rm -f echo-pong-local
```

## Part 3: Kubernetes

### Step 1: Create the cluster

It has two nodes, so the two replicas can run on different ones. Calico is needed because Minikube's default network ignores the NetworkPolicy.

```bash
minikube start -p echo-pong --driver docker --nodes 2 --memory 2200 --cni calico --kubernetes-version v1.37.0
```

**Check:**

```bash
kubectl config current-context
kubectl wait --for=condition=Ready nodes --all --timeout=180s
```

The context is `echo-pong`, and both nodes report `condition met`. If the context is different, run `kubectl config use-context echo-pong` before you continue.

### Step 2: Install the ingress

```bash
helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version 43.3.1 --namespace traefik --create-namespace --set service.spec.type=ClusterIP --wait --timeout 5m
```

**Check:** the output contains `STATUS: deployed`.

### Step 3: Create the namespace and the secret

```bash
kubectl apply -f k8s/namespace.yaml
kubectl -n echo-pong create secret generic echo-pong-token --from-file=token=secrets/token
```

**Check:** the output ends with `secret/echo-pong-token created`.

### Step 4: Make the image available

The cluster pulls the version set as `newTag` in `k8s/kustomization.yaml` from GitHub Container Registry. If that version is released and the package is public, **skip this step**.

If it isn't released yet, build it and load it into the cluster yourself:

```bash
docker build -t ghcr.io/yaliyano/echo-pong:0.1.0 .
minikube -p echo-pong image load ghcr.io/yaliyano/echo-pong:0.1.0
```

### Step 5: Deploy

```bash
kubectl apply -k k8s
kubectl -n echo-pong rollout status deployment/echo-pong --timeout=3m
```

**Check:**

```bash
kubectl -n echo-pong get pods -o wide
```

Two pods are `Running` and `1/1` ready, each on a different node. If a pod shows `ImagePullBackOff`, go back to step 4.

### Step 6: Call the app

Open a connection to the ingress and leave it running:

```bash
kubectl -n traefik port-forward svc/traefik 8082:80
```

In a second terminal, load the token again and run:

```bash
curl -i http://echo-pong.localhost:8082/health
curl -i http://echo-pong.localhost:8082/ping
curl -i -H "Authorization: Bearer $TOKEN" http://echo-pong.localhost:8082/ping
```

**Check:** 200, then 401, then 200. Use the full `echo-pong.localhost` name; plain `localhost` returns 404 because the ingress routes by host name.

### Step 7: Check zero downtime

Restart all pods while sending requests. This takes about a minute.

```bash
kubectl -n echo-pong rollout restart deployment/echo-pong
for i in $(seq 400); do curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOKEN" http://echo-pong.localhost:8082/ping; sleep 0.1; done | sort | uniq -c
```

**Check:** the only line is `400 200`, meaning 400 requests and all of them returned 200.

### Step 8: Check network isolation

Try to reach the app from another namespace, going around the ingress:

```bash
kubectl run probe --rm -i --restart=Never --image=busybox:1.37 -- wget -T 5 -O- http://echo-pong.echo-pong/health
```

**Check:** the output includes `download timed out`. An error about the pod failing is expected here.

### Clean up

Stop the port-forward with `Ctrl+C`, then:

```bash
minikube delete -p echo-pong
```

## Part 4: Published release

This works once a release exists and the package is public. Set the version, and pick the platform that matches your machine: `darwin_arm64`, `darwin_amd64`, `linux_arm64` or `linux_amd64`.

```bash
export VERSION=0.1.0
export PLATFORM=darwin_arm64
```

### Binary

```bash
mkdir -p dist
cd dist
curl -fLO "https://github.com/yaliyano/echo-pong/releases/download/v$VERSION/ping-pong-app_${VERSION}_$PLATFORM.tar.gz"
curl -fLO "https://github.com/yaliyano/echo-pong/releases/download/v$VERSION/checksums.txt"
shasum -a 256 --ignore-missing -c checksums.txt
tar -xzf "ping-pong-app_${VERSION}_$PLATFORM.tar.gz"
./ping-pong-app --mode=cli --password="$TOKEN" ping
cd ..
```

**Check:** the checksum line ends with `OK`, and the last command prints `"message": "pong"`. For server mode, run `./dist/ping-pong-app --mode=server` and use the checks from Part 1.

### Container image

```bash
docker buildx imagetools inspect "ghcr.io/yaliyano/echo-pong:$VERSION"
docker run --rm -v "$SECRET_FILE_PATH:/token:ro" -e SECRET_FILE_PATH=/token "ghcr.io/yaliyano/echo-pong:$VERSION" --mode=cli --password="$TOKEN" ping
```

**Check:** the first command lists both `linux/amd64` and `linux/arm64`. The second prints `"message": "pong"`. For server mode, use the Part 2 command with this image name.

Delete the `dist/` folder when you're done, because Git doesn't ignore it.

## Release, upgrade, roll back

```bash
git tag v0.1.1 && git push origin v0.1.1       # release, from a commit on main
```

Once the release finishes, set `newTag: 0.1.1` in `k8s/kustomization.yaml`, commit, and apply:

```bash
kubectl --context echo-pong apply -k k8s
kubectl --context echo-pong -n echo-pong rollout status deployment/echo-pong
```

To roll back, `git revert` that commit and apply again. In an emergency, `kubectl rollout undo` is faster, but Git then no longer matches the cluster until you revert there too.

The app reads its token only at startup, so after changing the Secret, run `kubectl rollout restart`.

## How the app shaped the design

| App behaviour | What we do |
|---|---|
| Sleeps 10s before opening its port | The liveness probe waits 15s, so slow starts aren't killed, and the readiness probe holds back traffic until the app answers |
| Exits immediately on SIGTERM | A 10s `preStop` sleep keeps the pod serving while the ingress stops routing to it. It is Kubernetes' built-in sleep, because the image has no shell |
| Returns 200 for any unknown path | Probes and tests use `/health` and `/ping`, never an arbitrary path |

## Decisions

**Compile with Go 1.27, not 1.24.** Go 1.24 no longer gets security fixes. The same app built with it fails our scan with 27 high or critical findings; built with 1.27.5 it has none. The `go 1.24` line in `go.mod` is a minimum version, so it didn't need to change.

**Distroless image.** It has no shell or package manager and runs as a non-root user. The build cross-compiles, so emulation is only used to smoke test arm64 in CI.

**Scan before publishing.** A release runs all CI checks first and publishes only if there are no high or critical findings. It then rebuilds from the same commit, Go version and pinned base images that CI scanned. The binaries come from the same Dockerfile as the image.

**Pinned inputs.** Actions are pinned to commit SHAs and base images to digests, so a moved tag can't change what we build or what runs with publishing rights. The two scanners are pinned by version only.

**Release only from `main`.** The release stops if the tagged commit isn't on `main`, so unfinished work can't be published by mistake.

**Small on purpose.** `go vet`, `govulncheck` and manifest schema checks were tried and removed. Trivy already covers the Go standard library, and the app has no other dependencies.

**Zero downtime.** Two replicas spread across nodes (upgrades too, because the spread rule ignores old pods), no old pod removed until a new one is ready, and a disruption budget for node drains.

**Isolation.** The namespace enforces the `restricted` Pod Security level. Pods have a read-only filesystem, no capabilities and no service account token. A NetworkPolicy allows traffic in only from the ingress and none out. Image pulls still work because the node does them, not the pod.

**Traefik.** ingress-nginx is retired and no longer gets security fixes.

**Plain Kustomize, no overlays.** There is one environment. With staging and production, this folder would become `base/`, with an overlay for each.

**Manual deploy.** GitHub's hosted runners can't reach a cluster on a laptop, and the pipeline holds no cluster credentials.

## What was tested

On a two-node local cluster, with the image loaded by hand before the first release:

| Test | Result |
|---|---|
| Constant requests through the ingress during an upgrade, a failed release and the recovery | 753 of 753 returned 200 |
| Deploy a version that doesn't exist | The rollout stalls and both old pods keep serving |
| Call the app from another namespace | Blocked |
| Reach the internet from a pod with the app's labels | Blocked, while a pod in another namespace could |
| Scan the app built with Go 1.24 | The scan fails, as it should |

## Known limits

- A request that takes longer than the 10s drain would be cut off. The app answers instantly, so this doesn't matter today; the proper fix is graceful shutdown in the app.
- CI only checks that the manifests render; it doesn't deploy them. Rollouts are tested only on the local cluster.
- The secret scan covers the current files, not the Git history.
- The published files are rebuilt after the scan, not scanned again themselves.
- Local traffic is plain HTTP.
- New vulnerabilities can appear after a release. There is no scheduled rescan of published images.

## In a real cloud

- Managed cluster with arm64 nodes across several zones, on private subnets, pulling images through a registry mirror or NAT.
- Deployment by a controller such as Argo CD that pulls from Git, instead of someone running `kubectl`.
- The token in a cloud secret manager, synced by External Secrets.
- TLS at the ingress through cert-manager.
- Images signed in the pipeline, deployed by digest, and verified on admission.

## AI usage

Claude Code was used to analyse the app, plan the work, write the files and run the checks.

- **Helped:** testing on a real cluster exposed a flaw in the first manifests. After an upgrade, both replicas ended up on the same node. The spread rule was fixed and retested.
- **Hurt:** its first network test was wrong. It reported the app's internet access as blocked, but the control pod failed too, because the test tool couldn't handle an HTTPS redirect. The test was replaced with a plain TCP check.
