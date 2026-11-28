# Supply Chain Security Pipeline

Build, scan, sign, enforce. Only images that passed CI checks and carry a valid signature can run in the cluster.

## Architecture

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
    I --> J{Kyverno<br/>verifyImages / ImageValidatingPolicy}
    J -- signature valid --> K[Pod admitted<br/>tag rewritten to digest]
    J -- no / bad signature --> L[Pod rejected]
```

The signing step only runs if the scan passes, and Kyverno rejects unsigned images. So a vulnerable or untrusted image cannot reach the cluster.

## Demo results

### 1. Signed image is admitted

```
$ kubectl run good --image=ghcr.io/soumithspeaks/supplychain:ba5aad9...
pod/good created

$ kubectl get pod good -o jsonpath='{.spec.containers[0].image}'
ghcr.io/soumithspeaks/supplychain:ba5aad9...@sha256:0ae2854cf6b8...

$ kubectl get pod good
NAME   READY   STATUS    RESTARTS   AGE
good   1/1     Running   0          30s
```

Kyverno verified the CI workflow's signature and rewrote the tag to a digest (`mutateDigest`), so the deployed image is immutable.

### 2. Unsigned image is blocked

An image pushed directly from my laptop (`docker push ...:manual`, never signed by CI):

```
$ kubectl run bad --image=ghcr.io/soumithspeaks/supplychain:manual
Error from server: admission webhook "ivpol.validate.kyverno.svc-fail-finegrained-
verify-signed-images" denied the request: Policy verify-signed-images failed:
image must be signed by the repository's CI workflow (signature verification failed);
verification details: image "...:manual@sha256:e59991ed...", attestor "github":
failed to verify cosign signatures: no signatures found
```

![Scenario 2 denial — full text saved as scenario2-denial.txt](docs/scenario2-denial.png)

### 3. Vulnerable image never gets signed

Branch `demo/vulnerable-base` (PR #1) changes the Dockerfile base to `python:3.8-slim`. The build succeeds, then the Trivy gate fails the job:

```
Total: 4 (HIGH: 4, CRITICAL: 0)   (debian 12.15)
X Process completed with exit code 1.
```

Push, SBOM, and sign steps never ran — see the red run on PR #1. Full log: `scenario3-trivy-failure.txt`.

![Scenario 3 — Trivy failing the PR run](docs/scenario3-trivy-failure.png)

## Decisions

**Why keyless signing over key pairs.** Keyless (Sigstore/Fulcio) issues a short-lived certificate from the GitHub Actions OIDC identity — there is no long-lived private key sitting in a secret that can leak, expire, or need rotation. The certificate identifies *which workflow in which repo* signed the image, and every signature is logged in Rekor, the public transparency log, so signing events are auditable.

**Why sign by digest, not tag.** Tags are mutable: anyone with push access can move `:latest` to a different image after it was reviewed. A digest (`sha256:...`) is the hash of the manifest and cannot change without becoming a different digest. Signing the digest binds the signature to the exact bits; Kyverno's `mutateDigest` also rewrites whatever tag was requested to its digest before verification, so the cluster always runs the thing that was signed.

**Why Trivy gates before signing.** A signature asserts "this image came from this trusted workflow" — not "this image is good." If we signed first, a vulnerable image would end up with a valid, trusted signature, and the cluster's signature check would happily admit it. Putting the scan before the sign step means a CVE finding stops the pipeline while the image still has no signature, so nothing vulnerable can ever become trustworthy.

**What this does NOT protect against.** A compromised dependency with no CVE yet (Trivy only knows published vulnerabilities, and `--ignore-unfixed` skips unpatched ones); malicious code committed to the repo itself — the pipeline will faithfully build, scan-clean, and sign it; a compromised workflow or GitHub identity — keyless proves which workflow signed, so if the workflow is tampered with, its signatures are still "valid." This is supply-chain integrity, not a substitute for code review or runtime security.

**What I would add next.** SLSA provenance attestations (`cosign attest` of build provenance, verified by policy, not just the SBOM); branch protection so unsigned/unreviewed workflow edits can't land on `main`; Dependabot for base images and pinned actions; and a policy that verifies attestation *contents* — e.g., require a signed SBOM with zero CRITICAL CVEs, not just a valid signature.

## Stack

| Concern | Tool |
|---|---|
| CI | GitHub Actions |
| Registry | GHCR (package public, no pull secrets) |
| SBOM | Syft (SPDX JSON) |
| Vulnerability scan | Trivy |
| Signing | Cosign keyless (GitHub OIDC) |
| Cluster | kind (local) |
| Admission policy | Kyverno `ImageValidatingPolicy` |

## Quickstart

```sh
make cluster     # kind create cluster --name sc --config k8s/kind-config.yaml
make kyverno     # helm install kyverno
make policy      # kubectl apply -f k8s/verify-policy.yaml
make deploy-good # signed image admitted (set TAG=<signed sha>)
make deploy-bad  # unsigned image denied
make clean       # kind delete cluster
```
