///|
pub extend ErrorKind with Eq::{equal}

///|
pub extend Span with Eq::{equal}

///|
pub extend DatalogError with Eq::{equal}

///|
pub extend DatalogError with Show::{to_string}

///|
pub extend Value with Eq::{equal}

///|
pub extend Value with Show::{to_string}

///|
pub extend ColType with Eq::{equal}

///|
pub extend LatticeKind with Eq::{equal}

///|
pub extend AggOp with Eq::{equal}

///|
pub extend RelSchema with Eq::{equal}

///|
pub extend StratumPlan with Eq::{equal}

///|
pub extend PlanSummary with Eq::{equal}

///|
pub extend JsonIntEncoding with Eq::{equal}

///|
pub extend ShredStep with Eq::{equal}

///|
pub extend ShredExpr with Eq::{equal}

///|
pub extend RelDeclSpan with Eq::{equal}

///|
pub extend DiagnosticReport with Eq::{equal}
