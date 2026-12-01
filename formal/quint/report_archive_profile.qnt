// Initial limits for the saved report format. Model instances can lower them
// to exhaustively check boundary transitions.
module ReportArchiveProfile {
  pure val mib = 1024 * 1024
  pure val window = 8 * mib
  pure val maxFrames = 4096
  pure val progressBytes = 256 * mib
  pure val reviewBytes = 64 * mib

  pure val progressJsonl = { line: 16 * mib, depth: 64, identities: 100000, retained: 128 * mib }
  pure val reviewJsonl = { ...progressJsonl, retained: 64 * mib }
  pure val progressRequired = { stored: 2048 * mib, decoded: 2048 * mib, attempts: 128 }
  pure val progressOptional = { stored: 512 * mib, decoded: 512 * mib, attempts: 64 }
}
