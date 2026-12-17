"""Restarts the Deployments whose settings changed in this install, upgrade or rollback (settings-restart.yaml).

Pods read their codacy-<component>-settings ConfigMap and Secret only when they start, and Helm restarts a pod only
when its own chart's objects change. So after Helm applies a release, this compares each component's settings hash
with the one recorded last time, in the codacy-settings-applied ConfigMap, and restarts the Deployments that load the
settings that changed, as `kubectl rollout restart` does. The first run only records the hashes. A component that
appears for the first time isn't restarted: its pods just started with these settings.

Talks to the Kubernetes API with the pod's service account, using only Python's standard library.
"""

import json
import os
import ssl
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

# Both overridable for tests
SA = os.environ.get("SERVICE_ACCOUNT_DIR", "/var/run/secrets/kubernetes.io/serviceaccount")
STATE = "codacy-settings-applied"


class Api:
    def __init__(self):
        self.namespace = open(f"{SA}/namespace").read().strip()
        self.base = os.environ.get("KUBERNETES_API") or (
            f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ['KUBERNETES_SERVICE_PORT']}"
        )
        self.token = open(f"{SA}/token").read().strip()
        self.ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")

    def call(self, method, path, body=None, content_type="application/json"):
        data = json.dumps(body).encode() if body is not None else None
        headers = {"Authorization": f"Bearer {self.token}", "Accept": "application/json", "Content-Type": content_type}
        request = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(request, context=self.ctx, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as e:
            if e.code == 404 and method == "GET":
                return None
            sys.exit(f"settings-restart: {method} {path} answered {e.code}: {e.read().decode()[:300]}")


def loaded_settings(deployment):
    """The ConfigMaps and Secrets a Deployment's pods load, by name."""
    spec = deployment["spec"]["template"]["spec"]
    names = set()
    for container in spec.get("containers", []) + spec.get("initContainers", []):
        for source in container.get("envFrom") or []:
            for kind in ("configMapRef", "secretRef"):
                if source.get(kind):
                    names.add(source[kind]["name"])
        for env in container.get("env") or []:
            for kind in ("configMapKeyRef", "secretKeyRef"):
                ref = (env.get("valueFrom") or {}).get(kind)
                if ref:
                    names.add(ref["name"])
    for volume in spec.get("volumes") or []:
        if volume.get("configMap"):
            names.add(volume["configMap"]["name"])
        if volume.get("secret"):
            names.add(volume["secret"]["secretName"])
    return names


def main(hashes_file):
    hashes = dict(line.split("=", 1) for line in open(hashes_file).read().split())
    api = Api()
    ns = api.namespace
    state_path = f"/api/v1/namespaces/{ns}/configmaps/{STATE}"
    state = api.call("GET", state_path)
    if state is None:
        api.call("POST", f"/api/v1/namespaces/{ns}/configmaps", {
            "apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": STATE, "labels": {"app.kubernetes.io/part-of": "codacy"}},
            "data": hashes,
        })
        print("settings-restart: recorded the settings of", len(hashes), "components; nothing to restart the first time")
        return

    applied = state.get("data") or {}
    changed = sorted(c for c, h in hashes.items() if c in applied and applied[c] != h)
    if changed:
        deployments = api.call("GET", f"/apis/apps/v1/namespaces/{ns}/deployments")["items"]
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        patch = {"spec": {"template": {"metadata": {"annotations": {"kubectl.kubernetes.io/restartedAt": now}}}}}
        for component in changed:
            name = f"codacy-{component}-settings"
            targets = sorted(d["metadata"]["name"] for d in deployments if name in loaded_settings(d))
            for target in targets:
                api.call("PATCH", f"/apis/apps/v1/namespaces/{ns}/deployments/{target}", patch,
                         "application/strategic-merge-patch+json")
            print(f"settings-restart: the {component} settings changed: restarted", ", ".join(targets) or "nothing")
    else:
        print("settings-restart: no component's settings changed")

    state["data"] = hashes
    api.call("PUT", state_path, state)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "/config/hashes")
