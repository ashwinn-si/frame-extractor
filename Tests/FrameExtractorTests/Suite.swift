import Testing

/// One test at a time: reading a video blocks its thread, and many at once can starve the decoder until everything stalls.
@Suite(.serialized, .timeLimit(.minutes(1))) enum FrameExtractorTests {}
