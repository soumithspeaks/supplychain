# Supply Chain Security Pipeline - demo targets
SHELL := powershell.exe

REPO    := ghcr.io/soumithspeaks/supplychain
# Last signed image sha (from a green CI run on main)
TAG     ?= ba5aad9b5ed4274fd14103eabfb7f9f3cd4dc392

cluster:
	kind create cluster --name sc --config k8s/kind-config.yaml

kyverno:
	helm repo add kyverno https://kyverno.github.io/kyverno/
	helm install kyverno kyverno/kyverno -n kyverno --create-namespace
	kubectl -n kyverno rollout status deploy --timeout=180s

policy:
	kubectl apply -f k8s/verify-policy.yaml

deploy-good:
	kubectl run good --image=$(REPO):$(TAG)

deploy-bad:
	kubectl run bad --image=$(REPO):manual

clean:
	kind delete cluster --name sc

.PHONY: cluster kyverno policy deploy-good deploy-bad clean
