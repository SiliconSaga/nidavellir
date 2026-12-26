#!/usr/bin/env bash
# Evaluates the templatePatch of the keycloak and vegvisir ApplicationSets and
# applies the result with kustomize, as ArgoCD does. check-appsets.sh only reads
# their text. ArgoCD's engine is Go templates plus sprig, and so is
# function-go-templating, so crossplane render does the evaluating.
# Needs Docker, the crossplane CLI, kubectl and yq. Run from the nidavellir root.
set -euo pipefail
tmp=$(mktemp -d "${TMPDIR:-/tmp}/appset-patches.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
fail=0
want() { # $1=label $2=got $3=wanted
    if [[ "$2" != "$3" ]]; then echo "FAIL $1: got '$2', wanted '$3'" >&2; fail=1; fi
}

cat > "$tmp/xr.yaml" <<'EOF'
apiVersion: test.siliconsaga.org/v1alpha1
kind: XPatchCheck
metadata:
  name: patch-check
EOF

# evaluate <app> <environment> <domain> <tls-domains>: the patch on stdout.
# identity.sh always writes the annotations, so "unset" is an empty string.
evaluate() {
    {
        cat <<EOF
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: patch-check
spec:
  mode: Pipeline
  compositeTypeRef:
    apiVersion: test.siliconsaga.org/v1alpha1
    kind: XPatchCheck
  pipeline:
  - step: evaluate
    functionRef:
      name: function-go-templating
    input:
      apiVersion: gotemplating.fn.crossplane.io/v1beta1
      kind: GoTemplate
      source: Inline
      inline:
        template: |
          apiVersion: v1
          kind: ConfigMap
          metadata:
            name: patch
            annotations:
              gotemplating.fn.crossplane.io/composition-resource-name: patch
          data:
            patch: |
              # evaluated
              {{- with (dict "metadata" (dict "labels" (dict "nordri.siliconsaga.org/environment" "$2") "annotations" (dict "nordri.siliconsaga.org/domain" "$3" "nordri.siliconsaga.org/tls-domains" "$4" "nordri.siliconsaga.org/gcp-project" "example-project"))) }}
EOF
        yq -r '.spec.templatePatch' "apps/$1-app.yaml" | tr -d '\r' | sed '/^$/d; s/^/              /'
        echo '              {{- end }}'
    } > "$tmp/composition.yaml"
    crossplane render "$tmp/xr.yaml" "$tmp/composition.yaml" tests/render/functions.yaml > "$tmp/rendered.yaml" 2> "$tmp/render.err" || return 1
    yq -r 'select(.kind == "ConfigMap") | .data.patch' "$tmp/rendered.yaml" | tr -d '\r'
}

# build <app> <source dir> <path in it>: the manifests with the evaluated patch.
build() {
    rm -rf "$tmp/build"; mkdir "$tmp/build"; cp -r "$2" "$tmp/build/src"
    {
        printf 'resources:\n  - src%s\n' "$3"
        yq '.spec.source.kustomize // {}' "$tmp/patch.yaml"
    } > "$tmp/build/kustomization.yaml"
    kubectl kustomize "$tmp/build" > "$tmp/built.yaml"
}
field() { yq -N "select(.kind == \"$1\" and .metadata.name == \"$2\") | $3" "$tmp/built.yaml" | tr -d '\r'; }

evaluate keycloak gke example.org "" > "$tmp/patch.yaml" || { cat "$tmp/render.err" >&2; exit 1; }
build keycloak keycloak ""
want "gke route host" "$(field HTTPRoute keycloak '.spec.hostnames | join(",")')" "keycloak.example.org"
want "gke issuer" "$(field Keycloak keycloak '.spec.hostname.hostname')" "https://keycloak.example.org"
want "gke strict" "$(field Keycloak keycloak '.spec.hostname.strict')" "true"
want "gke backchannel" "$(field Keycloak keycloak '.spec.hostname.backchannelDynamic')" "true"

evaluate keycloak homelab lab.example "" > "$tmp/patch.yaml" || { cat "$tmp/render.err" >&2; exit 1; }
build keycloak keycloak ""
want "homelab route host" "$(field HTTPRoute keycloak '.spec.hostnames | join(",")')" "keycloak.lab.example"
want "homelab strict" "$(field Keycloak keycloak '.spec.hostname.strict')" "false"
want "homelab has a pinned issuer" "$(field Keycloak keycloak '.spec.hostname | has("hostname")')" "false"

cert() { field Certificate wildcard-cmdbee '.spec.dnsNames | join(",")'; }
evaluate vegvisir gke example.org "" > "$tmp/patch.yaml" || { cat "$tmp/render.err" >&2; exit 1; }
build vegvisir vegvisir/manifests /overlays/gke
want "certificate, domain only" "$(cert)" "example.org,*.example.org"
evaluate vegvisir gke example.org "a.example,example.org,b.example" > "$tmp/patch.yaml" || { cat "$tmp/render.err" >&2; exit 1; }
build vegvisir vegvisir/manifests /overlays/gke
want "certificate, more domains" "$(cert)" "example.org,*.example.org,*.a.example,*.b.example"

for app in keycloak vegvisir; do
    if evaluate "$app" gke "" "" > /dev/null; then
        echo "FAIL $app: rendered without a domain" >&2; fail=1
    elif ! grep -q 'identity: domain annotation missing' "$tmp/render.err"; then
        echo "FAIL $app: a missing domain failed for another reason:" >&2; cat "$tmp/render.err" >&2; fail=1
    fi
done

[[ $fail -eq 0 ]] && echo "appset patch checks: PASS"
exit $fail
