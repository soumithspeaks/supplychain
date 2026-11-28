# Supply Chain Security Pipeline

Build, scan, sign, enforce. Only images that passed CI checks and carry a valid signature can run in the cluster.

## The problem

An image in a registry is just a blob — nothing stops someone from pushing an image with known vulnerabilities, an image built by a laptop instead of CI, or an image that was reviewed last week and quietly replaced today. This project makes trust *verifiable*: an image can only reach the cluster if CI built it, CI's vulnerability scan passed, and CI signed it.

## How it works

```mermaid
flowchart LR
    A[git push] --> B[GitHub Actions]
    B --> C[Build image]
    C --> D{Trivy scan<br/>HIGH/CRITICAL gate}
    D -- fails --> E[Job stops<br/>nothing pushed or signed]
    D -- passes --> F[Push to GHCR]
    F --> G[Syft SBOM]
    G --> H[Cosign keyless sign<br/>+ attest SBOM]
    H --> I[kind cluster]
    I --> J{Kyverno ImageValidatingPolicy<br/>verify signature at admission}
    J -- signature valid --> K[Pod admitted<br/>tag rewritten to digest]
    J -- no / bad signature --> L[Pod rejected]
```

The chain has three legs, each one gating the next:

1. **Build & scan (GitHub Actions).** Every push to `main` and every PR builds the image and runs Trivy. A single HIGH or CRITICAL CVE fails the job — this happens **before** the image is pushed or signed, so a vulnerable image never gets a trustworthy signature. PRs build and scan only; they never push or sign.

2. **Sign & attest (Cosign keyless).** If the scan passes on `main`, the image goes to GHCR, Syft generates an SPDX SBOM, and Cosign signs the image **by digest** using a short-lived certificate from GitHub's OIDC identity — no signing keys to store or rotate. The SBOM is attached as an attestation, so "what's inside this image" is signed together with the image itself.

3. **Enforce (Kyverno admission policy).** A kind cluster runs Kyverno with an `ImageValidatingPolicy` that intercepts every Pod creation in the `default` namespace. Images matching `ghcr.io/soumithspeaks/supplychain*` must carry a valid signature from *this repo's* workflow on `main` — verified against GitHub's OIDC issuer and the Rekor transparency log. The policy also rewrites the tag to its digest before admission, so the cluster always runs the exact bytes that were signed.

The result: **vulnerable** images die at the scan gate, **untrusted** images (pushed outside CI) die at admission, and only images that passed both checks can start.

## What each piece is

| Concern | Tool | Why |
|---|---|---|
| CI | GitHub Actions | Native OIDC identity for keyless signing |
| Registry | GHCR (package public) | No pull secrets needed; tied to the repo |
| SBOM | Syft (SPDX JSON) | Signed inventory of every component in the image |
| Vulnerability scan | Trivy | Fails on HIGH/CRITICAL, skips unfixable (`--ignore-unfixed`) |
| Signing | Cosign keyless | Short-lived cert from OIDC, logged in Rekor — no keys to manage |
| Cluster | kind | Full Kubernetes locally/in CI, no cloud account |
| Admission policy | Kyverno `ImageValidatingPolicy` | Signature check as a webhook; deny anything untrusted |

## How to run and test it

Everything runs on GitHub — **you only need a browser**.

### Test 1: full pipeline (build → scan → SBOM → sign → attest → e2e)

1. Open **https://github.com/soumithspeaks/supplychain/actions**
2. Click **pipeline** in the left sidebar → **Run workflow** → select `main` → press the green **Run workflow** button
3. Watch the two jobs:

```
✓ build-scan-sign   build → Trivy scan → SBOM → push to GHCR → sign → attest
✓ e2e-cluster       verify signature → kind cluster → Kyverno → policy →
                    scenario 1 (signed image admitted + rewritten to digest) →
                    scenario 2 (unsigned image denied) → cleanup
```

Both green = the whole supply chain is verified end-to-end. Every push to `main` runs this automatically — no button needed.

The job names are the checks, so a red run tells you exactly which stage broke.

### Test 2: vulnerability gate (PR must fail)

Open a pull request that makes the image vulnerable (branch `demo/vulnerable-base`, [PR #1](https://github.com/soumithspeaks/supplychain/pull/1), changes the base image to `python:3.8-slim`):

- The workflow **fails at the Trivy step** (`Total: 4 (HIGH: 4, CRITICAL: 0)`)
- Push, SBOM, and sign steps never run — the image gets no signature and cannot reach any cluster

To reproduce: create a branch, change `FROM python:3.12-slim` to an old base in `app/Dockerfile`, push, open a PR.

### Test 3: signature verification (proves signing really happened)

Any green `main` run publishes a signed image. From the run's summary or the Actions page you can copy the commit SHA, then anyone can verify offline:

```sh
cosign verify ghcr.io/soumithspeaks/supplychain:<sha> \
  --certificate-identity "https://github.com/soumithspeaks/supplychain/.github/workflows/pipeline.yml@refs/heads/main" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Returns the signature **and** the SBOM attestation (`spdx.dev/Document`). The e2e job performs this same verification on every run.

### Optional: run the cluster locally instead

The Makefile reproduces the same setup on your machine (requires docker, kind, kubectl, helm, cosign):

```sh
make cluster       # kind create cluster --name sc --config k8s/kind-config.yaml
make kyverno       # helm install kyverno + wait for rollout
make policy        # kubectl apply -f k8s/verify-policy.yaml
make deploy-good   # signed image admitted (set TAG=<signed sha>)
make deploy-bad    # unsigned image denied
make clean         # kind delete cluster
```

Check the policy with `kubectl get ivpol` — `verify-signed-images` must show `READY: true`.

## Demo results

### 1. Signed image is admitted (and made immutable)

```
$ kubectl run good --image=ghcr.io/soumithspeaks/supplychain:ba5aad9...
pod/good created

$ kubectl get pod good -o jsonpath='{.spec.containers[0].image}'
ghcr.io/soumithspeaks/supplychain:ba5aad9...@sha256:0ae2854cf6b8...

$ kubectl get pod good
NAME   READY   STATUS    RESTARTS   AGE
good   1/1     Running   0          30s
```

Kyverno verified the CI workflow's signature and appended the digest (`mutateDigest`), so the deployed image is pinned to the exact bits that were scanned and signed.

### 2. Unsigned image is blocked

An image pushed directly from a laptop (`docker push ...:manual`, never signed by CI):

```
$ kubectl run bad --image=ghcr.io/soumithspeaks/supplychain:manual
Error from server: admission webhook "ivpol.validate.kyverno.svc-fail-finegrained-
verify-signed-images" denied the request: Policy verify-signed-images failed:
image must be signed by the repository's CI workflow (signature verification failed);
verification details: image "...:manual@sha256:e59991ed...", attestor "github":
failed to verify cosign signatures: no signatures found
```

### 3. Vulnerable image never gets signed

Branch `demo/vulnerable-base` (PR #1) changes the Dockerfile base to `python:3.8-slim`. The build succeeds, then the Trivy gate fails the job:

```
Total: 4 (HIGH: 4, CRITICAL: 0)   (debian 12.15)
X Process completed with exit code 1.
```

Push, SBOM, and sign never ran — a red run on the PR is the evidence.

> Screenshots: add `docs/scenario2-denial.png` and `docs/scenario3-trivy-failure.png` (from the PR #1 run and the denial message) to complete the visual record.

## Decisions

**Why keyless signing over key pairs.** Keyless (Sigstore/Fulcio) issues a short-lived certificate from the GitHub Actions OIDC identity — there is no long-lived private key sitting in a secret that can leak, expire, or need rotation. The certificate identifies *which workflow in which repo* signed the image, and every signature is logged in Rekor, the public transparency log, so signing events are auditable.

**Why sign by digest, not tag.** Tags are mutable: anyone with push access can move `:latest` to a different image after it was reviewed. A digest (`sha256:...`) is the hash of the manifest and cannot change without becoming a different digest. Signing the digest binds the signature to the exact bits; Kyverno's `mutateDigest` also rewrites whatever tag was requested to its digest before verification, so the cluster always runs the thing that was signed.

**Why Trivy gates before signing.** A signature asserts "this image came from this trusted workflow" — not "this image is good." If we signed first, a vulnerable image would end up with a valid, trusted signature, and the cluster's signature check would happily admit it. Putting the scan before the sign step means a CVE finding stops the pipeline while the image still has no signature, so nothing vulnerable can ever become trustworthy.

**What this does NOT protect against.** A compromised dependency with no CVE yet (Trivy only knows published vulnerabilities, and `--ignore-unfixed` skips unpatched ones); malicious code committed to the repo itself — the pipeline will faithfully build, scan-clean, and sign it; a compromised workflow or GitHub identity — keyless proves which workflow signed, so if the workflow is tampered with, its signatures are still "valid." This is supply-chain integrity, not a substitute for code review or runtime security.

**What I would add next.** SLSA provenance attestations (signed build provenance verified by policy, not just the SBOM); branch protection so unsigned/unreviewed workflow edits can't land on `main`; Dependabot for base images and pinned actions; and a policy that verifies attestation *contents* — e.g., require a signed SBOM with zero CRITICAL CVEs, not just a valid signature.

## Repo layout

```
.
├── app/                      # tiny Flask app: GET / returns "ok", GET /health
│   ├── app.py
│   ├── requirements.txt      # pinned versions
│   ├── Dockerfile            # python:3.12-slim, non-root user, patched OS packages
│   └── .dockerignore
├── .github/workflows/
│   └── pipeline.yml          # build → Trivy gate → SBOM → sign → attest → e2e cluster tests
├── k8s/
│   ├── kind-config.yaml      # single-node cluster
│   ├── verify-policy.yaml    # Kyverno ImageValidatingPolicy (signature enforcement)
│   └── deployment.yaml       # plain Deployment, deployed with kubectl
├── Makefile                  # optional local setup: cluster, kyverno, policy, deploy-good/bad, clean
└── README.md
```
