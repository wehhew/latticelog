name = "wehhew/latticelog_k8s_yaml_audit"

version = "0.3.0"

license = "Apache-2.0"

description = "Standalone pure-MoonBit offline Kubernetes YAML RBAC auditor combining yuxuan-fan/moonmark YAML 1.2 parsing with wehhew/latticelog Lattice Datalog."

import {
  "wehhew/latticelog@0.3.0",
  "yuxuan-fan/moonmark@0.36.3",
}

warnings = "+test_unqualified_package+unqualified_local_using+missing_doc+unnecessary_view_op+unnecessary_annotation+implicit_impl_as_method"
