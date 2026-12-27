import Testing

/// The suites that share process-wide state run one at a time inside this one.
@Suite(.serialized) enum SharedState {}
