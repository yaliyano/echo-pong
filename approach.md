# My approach: ping-pong app deployment

How I took the app from source code to a running Kubernetes deployment, and why it is built this way. The application code is unchanged.

## The steps I took

### Step 1: Understand the task

I read the README to separate what is required from what is optional, and then read the app's code, because the way it behaves decides how it has to be deployed. Five things stood out:

- It waits 10 seconds before it accepts requests, so Kubernetes must not send traffic too early or restart it too soon.
- It stops immediately when told to, so an upgrade could cut off requests.
- It reads the secret from a file, once, when it starts.
- It answers 200 on any unknown path, so a careless health check would always pass.
- The README lists Go 1.24, which no longer gets security fixes, while the task forbids high and critical vulnerabilities.

### Step 2: Plan the solution

I decided on the main choices before writing files:

- **Leave the app's code unchanged.** I treated it as another team's app and solved its limits in the deployment.
- **Kustomize and a manual deploy.** I first considered a Helm chart with Argo CD. For one small service on a laptop, they add more to set up and explain than they solve.
- **Minikube with two nodes,** so I could check that the replicas really run on different machines.
- **A public image,** so the cluster can pull it without storing credentials. The code is already public and the image contains no secrets, so a private image would hide nothing. For a company app I would use a private registry.

### Step 3: Build the first version

I started with the Dockerfile, because everything else depends on the image, and scanned and ran it on both architectures. Then I wrote the manifests around the findings from step 1, and a first version of the pipelines.

### Step 4: Test it on a real cluster

Valid files don't prove that an app stays up, so I deployed it and sent constant requests while upgrading it and while deploying a broken version. No request failed, but the test showed that both replicas had landed on the same node after an upgrade. If that node had failed, the app would have gone down. I fixed the rule that spreads them and tested again.

### Step 5: Simplify

The first version worked, but it was too long for this task. I asked what each line was for and removed what only repeated defaults or other checks. The four main files went from 278 lines to 165, and I ran all the tests again afterwards.

### Step 6: Improve the pipelines

My first release pipeline started from a Git tag and built the image again for the release. That meant the released image wasn't exactly the one that had been scanned. I changed it to a flow I know from a previous job: check the pull request, build once after the merge, and only add the version tag when I publish the release. I also protected `main`, so nothing gets in without a pull request and passing checks.

### Step 7: Release it for real

I published `v0.1.0` and `v0.1.1` through the pipelines, then checked what only a real release can prove: the cluster pulls the image without a login, and the downloaded binaries match their checksums.

### Step 8: Review everything again

I went back to the README and checked each requirement against the finished work. The task says that all images must pass security scans, so I asked whether Traefik met that too. Only my own image had been scanned so far, and scanning Traefik showed two high-severity vulnerabilities. I moved to a newer version that fixes one, compared the alternatives, and wrote down why I accept the other.

## Decisions

**Three pipelines, one for each stage.** This is how a change gets from a pull request to the cluster:

```
pull request to main  -> pull-request-checks.yml:     secret scan, build, vulnerability scan, smoke test
merge to main         -> build-and-draft-release.yml: build once, scan, push image, draft release
I publish the draft   -> publish-release.yml:         add the version tag to that same image
I deploy locally      -> kubectl apply -k k8s
```

**Go 1.27 instead of 1.24.** Go 1.24 no longer gets security fixes. The same app built with it fails the scan with 27 high or critical findings, and with 1.27 it has none. The `go 1.24` line in `go.mod` is only a minimum, so the code didn't change.

**Distroless image.** It has no shell or package manager and runs as a non-root user. The build cross-compiles, so emulation is only used to smoke test arm64 on pull requests.

**ARM64 first.** The image is built for x86 and ARM64. The Deployment prefers ARM64 nodes, but still runs on x86 if there are none.

**Checks before the merge.** Problems show up on the pull request, before the code reaches `main`. `main` is protected, so nothing gets in without a pull request and green checks. After the merge only the vulnerability scan runs again, because it covers the image that ships.

**Build once, then retag.** After the merge, the image is built once, scanned, and pushed under its commit ID. Publishing the release only adds the version tag to that same image, so what was scanned is what ships, and every version can be traced to a commit. Nothing is pushed if the scan finds a high or critical vulnerability. The pipeline stops at a draft release, and a person publishes it. A release from a commit outside `main` fails, because only `main` has a built and scanned image.

**Pinned inputs.** Actions are pinned to commit SHAs, and the base images and scanners to digests. A moved or tampered tag can't change what gets built or what runs with publishing rights.

**Zero downtime.** Two replicas run on different nodes, and no old pod is removed until a new one is ready, so a version that fails to start doesn't take the app down. Three settings handle the app's behaviour: the readiness probe holds back traffic until `/health` answers, the liveness probe waits 15 seconds so a slow start isn't killed, and a 10-second `preStop` sleep keeps a pod serving while the ingress stops sending it traffic.

**Isolation.** The namespace enforces the `restricted` Pod Security level. Pods have a read-only filesystem, no capabilities and no service account token. A NetworkPolicy allows traffic in only from the ingress and none out. Minikube's default network ignores such policies, so the cluster runs Calico, and I tested the isolation in both directions. Image pulls still work because the node does them, not the pod.

**Secret kept out of Git.** The Deployment only refers to a secret named `echo-pong-token`. It is created by hand in the cluster and mounted as a read-only file.

**Traefik as the ingress.** It is the only way in to the app, and it runs as non-root with a read-only filesystem. The better-known ingress-nginx is retired and no longer gets security fixes.

**Plain Kustomize, no overlays.** One environment doesn't need them. Staging and production would each get an overlay.

**Manual deploy.** GitHub's hosted runners can't reach a cluster on a laptop. I knew the ways around that, and chose not to add them for one small service:

- **Argo CD:** right for production, but here it is more to set up than the app itself.
- **A temporary cluster in the pipeline:** makes every run longer, and doesn't change where the app is deployed.
- **My laptop as a GitHub runner:** risky on a public repo, because someone else's pull request could run code on it.

**The trade-off:** a temporary cluster would catch a broken manifest before the release, and my pipeline doesn't. I accepted that to keep the pipeline short and effective.

With a manual deploy, the pipeline also holds no cluster credentials. To release a new version, I change one number, `newTag` in `k8s/kustomization.yaml`, and merge it to `main`. The pipeline drafts a release with that version, I publish it, and then deploy with `kubectl apply -k k8s`. A rollback sets the number back, so Git always shows which version should be running.

## Walls I hit

| Problem | What I tried | Where I ended up |
|---|---|---|
| After an upgrade, both replicas ran on the same node | The spread rule was counting the old pods too | The rule now counts only pods of the same version |
| I wanted a draft release to start the pipeline, but GitHub doesn't run workflows for drafts | Starting it from a tag, and from a published release | Turned it around: merging starts the pipeline, and the pipeline creates the draft |
| The Traefik image has high-severity findings | A newer version fixed one of two. HAProxy and Contour with Envoy weren't clean either | Accepted the last one, listed under known limits, and moved on |
| The objective asks for a pipeline that also deploys, but GitHub can't reach a cluster on my laptop | I compared three ways around it (see "Manual deploy" under [Decisions](#decisions)). Each adds more than one small service needs | The pipeline builds, scans and releases, and I deploy with one command. In a real cloud, Argo CD would do it |
| Minikube refused to drain a node, because of one of its own system pods | One attempt | Moved on. The disruption budget, which stops maintenance from taking down both replicas at once, is in place but not tested |

## What I left out, and why

Security scanners and common practice also suggest these. I looked at each one and decided it doesn't earn its place here:

| Suggestion | Why I left it out |
|---|---|
| `HEALTHCHECK` in the Dockerfile | Kubernetes ignores it and uses its own probes. The image also has no shell or `curl` to run one |
| CPU limit | It can slow the app down even when the node has spare CPU. The memory limit stays, because it protects the node |
| Remove Git credentials after checkout | The risk is leaking them in uploaded build files, and the pipelines upload none |
| `go vet`, `govulncheck` and manifest schema checks | The build catches compile errors, Trivy already checks the Go standard library, and a manifest mistake shows up on the first deploy |

## How I tested it

### Set up the cluster

`kubectl apply -k k8s` isn't enough on a new cluster. It also needs Calico (so the network rules are enforced), Traefik (the way in to the app) and the secret. From the root of the repo:

```bash
minikube start -p echo-pong --driver docker --nodes 2 --memory 2200 --cni calico --kubernetes-version v1.37.0
helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version 43.3.1 --set image.tag=v3.8.3 --namespace traefik --create-namespace --set service.spec.type=ClusterIP --wait --timeout 5m
kubectl apply -f k8s/namespace.yaml
openssl rand -hex 16 | kubectl -n echo-pong create secret generic echo-pong-token --from-file=token=/dev/stdin
kubectl apply -k k8s
kubectl -n echo-pong rollout status deployment/echo-pong
```

**Note:** the Traefik command warns that `v3.8.3` is a "non-standard image tag", because this chart version was made for `v3.8.2`. I chose the newer version on purpose: it fixes a high-severity vulnerability, and it worked in all my tests.

### Is the app OK?

```bash
kubectl -n echo-pong get pods -o wide
```

**Expected:** two pods, `1/1` and `Running`, on two different nodes.

Open a connection to the app and leave it running:

```bash
kubectl -n traefik port-forward svc/traefik 8082:80
```

In a second terminal:

```bash
TOKEN=$(kubectl -n echo-pong get secret echo-pong-token -o jsonpath='{.data.token}' | base64 -d)
curl -i http://echo-pong.localhost:8082/health
curl -i http://echo-pong.localhost:8082/ping
curl -i -H "Authorization: Bearer $TOKEN" http://echo-pong.localhost:8082/ping
```

**Expected:** 200 with `healthy`, then 401, then 200 with `pong`.

### Does it stay up during a restart?

```bash
kubectl -n echo-pong rollout restart deployment/echo-pong
for i in $(seq 400); do curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOKEN" http://echo-pong.localhost:8082/ping; sleep 0.1; done | sort | uniq -c
```

**Expected:** only `400 200`, meaning that all 400 requests returned 200.

### Does it survive a broken version?

```bash
kubectl -n echo-pong set image deployment/echo-pong echo-pong=ghcr.io/yaliyano/echo-pong:9.9.9
sleep 15
kubectl -n echo-pong get pods
kubectl apply -k k8s
```

**Expected:** the new pod shows an image pull error, and two old pods stay `Running`. The last command repairs it.

### Is it locked down?

```bash
kubectl -n echo-pong run root-test --image=busybox:1.37
kubectl run probe --rm -i --restart=Never --image=busybox:1.37 -- wget -T 5 -O- http://echo-pong.echo-pong/health
```

**Expected:** the first is refused with `violates PodSecurity`. The second, from another namespace, ends in `download timed out`.

### Other results

| What I checked | Result |
|---|---|
| CLI and server modes, as a Go binary and in Docker | Both work, and a wrong password or missing token is refused |
| Constant requests during an upgrade, a broken version and the recovery | 934 of 934 returned 200 |
| Reaching the internet from a pod with the app's labels | Blocked, while a pod without them could |
| The released image after retagging | `0.1.0` is the same image as its `sha-<commit>` build |

Remove the cluster with `minikube delete -p echo-pong`.

## Simple on purpose, and known limits

This is not production-grade, by choice. There is one environment, a cluster on a laptop, and a person who deploys.

- A request that takes longer than the 10s drain would be cut off. The app answers instantly, so this doesn't matter today. The real fix is graceful shutdown in the app, which I left unchanged.
- The app itself has gaps I would raise with its developers: the server has no timeouts, so slow connections can tie it up, the token comparison isn't timing-safe, and there are no unit tests.
- The pipelines only check that the manifests render; they don't deploy them. Rollouts are tested only on the local cluster.
- The secret scan covers the current files, not the Git history.
- The downloadable binaries aren't scanned separately. They come from the same code and Go version as the scanned image.
- The Traefik image (v3.8.3) has one high-severity finding, CVE-2026-124747, in resuming FTP downloads with `wget`. This setup never does that. My own image has none.
- Local traffic is plain HTTP.
- New vulnerabilities can appear after a release. There is no scheduled rescan of published images.

## In a real cloud

On AWS, for example, I would build a fuller setup:

- **Network traffic:** a Route 53 DNS zone points to CloudFront, which handles HTTPS, filters attacks with AWS WAF and serves as the CDN. CloudFront forwards requests to an Application Load Balancer (ALB), which replaces Traefik and spreads traffic over several zones. The API's answers would not be cached, because they need a token and change on every request.
- **Cluster:** EKS with ARM64 (Graviton) nodes across several zones, on private subnets with no public addresses.
- **Images:** a private registry that the nodes access with their own identity. Images are signed in the pipeline, deployed by digest, and verified before they run.
- **Deployment:** Argo CD pulls changes from Git, so nobody runs `kubectl` by hand.
- **Monitoring:** metrics, logs and alerts, so a problem is noticed before users report it.
- **Updates:** Dependabot opens pull requests for new versions, because pinned versions get old and vulnerable if nobody updates them.
- **Secrets:** the token lives in AWS Secrets Manager and reaches the cluster through External Secrets.

**Why a CDN if nothing is cached?** CloudFront still handles HTTPS and blocks attacks close to the user, before they reach the cluster.

**Why does the ALB replace Traefik?** It does the same job, but AWS runs it and spreads it over several zones, so it isn't a single point of failure. In my setup Traefik runs as a single copy, which is fine on a laptop.

## AI usage

I led the work and made the technical decisions: I set the scope, chose between the options, designed the release flow and decided what to keep simple. I also protected `main`, reviewed and merged the pull requests, and published the releases. Claude Code worked under my direction: it analysed the app, drafted a plan, wrote most of the files and ran most of the tests. I checked each step it made, questioned it throughout, and redirected it when I disagreed.

**Where AI helped**

- Testing on a real cluster showed that both replicas could land on the same node.
- It flagged details that are easy to overlook, such as Go 1.24 no longer receiving security fixes.

**Where AI hurt, and where I intervened**

- I was most critical about how to deploy to Kubernetes. I weighed Helm against Kustomize, Argo CD against a manual deploy, and a public image against a private one, and questioned the settings in the manifests until each had a clear reason.
- Its first version was overbuilt for the assignment. I challenged what each part was for, and had it cut down.
- Its first pipeline rebuilt the image for the release. I replaced that approach with a flow I know from a previous job, so the scanned image is the one that ships.
- It had only scanned my own image. I asked whether Traefik met the requirements too, and that uncovered two high-severity vulnerabilities.
