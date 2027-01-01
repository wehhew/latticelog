name = "wehhew/latticelog_cli"

version = "0.2.2"

license = "Apache-2.0"

description = "Standalone native CLI and persistent JSONL daemon for wehhew/latticelog."

preferred_target = "native"

import {
  "wehhew/latticelog@0.2.2",
  "wehhew/latticelog_codegen@0.2.2",
}

warnings = "+test_unqualified_package+unqualified_local_using+missing_doc+unnecessary_view_op+unnecessary_annotation+implicit_impl_as_method"
