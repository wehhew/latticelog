name = "wehhew/ci_audit"

version = "0.2.1"

license = "LicenseRef-MITNC-1.0"

description = "Zero-dependency Dogfooding CI self-audit gate powered by wehhew/latticelog."

import {
  "wehhew/latticelog@0.2.1",
}

warnings = "+test_unqualified_package+unqualified_local_using+missing_doc+unnecessary_view_op+unnecessary_annotation+implicit_impl_as_method"
