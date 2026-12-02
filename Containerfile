FROM scratch
COPY skills/ /skills/
COPY documentation/openshift-docs/docs/ /skills/documentation/openshift-docs/docs/
COPY documentation/kubernetes-docs/docs/ /skills/documentation/kubernetes-docs/docs/

LABEL distribution-scope="public" \
      url="https://github.com/openshift/agentic-skills"
