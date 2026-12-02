.context_window as $context
| {
    provider: "claude-code",
    source: $src,
    observedAt: $now,
    # A window without both values is dropped rather than sent as null: the
    # backend rejects nulls, and one bad window must not discard the other. A
    # window whose reset already passed no longer exists, so its value is stale.
    windows: [
      (.rate_limits.five_hour // empty
        | select(.used_percentage != null and .resets_at != null and .resets_at > $now)
        | { id: "five_hour", usedPercentage: .used_percentage, resetsAt: .resets_at }),
      (.rate_limits.seven_day // empty
        | select(.used_percentage != null and .resets_at != null and .resets_at > $now)
        | { id: "seven_day", usedPercentage: .used_percentage, resetsAt: .resets_at })
    ]
  }
  + (
    if (
      $context.total_input_tokens != null and
      $context.total_output_tokens != null and
      $context.context_window_size != null and
      $context.used_percentage != null
    ) then {
      context: {
        inputTokens: $context.total_input_tokens,
        outputTokens: $context.total_output_tokens,
        windowSize: $context.context_window_size,
        usedPercentage: $context.used_percentage
      }
    } else {} end
  )
