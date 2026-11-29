    # Provider-issued token shapes and PEM blocks are redacted after the sed
    # chain, so every mask reaches the caller in its public form. Only a token
    # body is masked, never its issued prefix.
    BEGIN { pem_open = 0 }
    function mask_body(s, re, keep, min_match,    out, rest, m, body) {
      out = ""; rest = s
      while (match(rest, re)) {
        m = substr(rest, RSTART, RLENGTH)
        body = substr(m, keep + 1)
        if (RLENGTH < min_match) {
          out = out substr(rest, 1, RSTART + RLENGTH - 1)
          rest = substr(rest, RSTART + RLENGTH)
        } else {
          out = out substr(rest, 1, RSTART - 1) substr(m, 1, keep) "***REDACTED***"
          rest = substr(rest, RSTART + RLENGTH)
        }
      }
      return out rest
    }
    # The OpenAI-style token keeps four characters and masks a body of at
    # least 35 characters, including a trailing run of the wider alphabet.
    function mask_google(s,    out, rest, m, body, k, c) {
      out = ""; rest = s
      while (match(rest, /AIza[A-Za-z0-9_-]+/)) {
        m = substr(rest, RSTART, RLENGTH)
        body = substr(m, 5)
        if (length(body) >= 35) {
          k = RLENGTH
          c = substr(rest, RSTART + k, 1)
          while (c ~ /^[A-Za-z0-9_=-]$/) {
            k++
            c = substr(rest, RSTART + k, 1)
          }
          out = out substr(rest, 1, RSTART - 1) "AIza***REDACTED***"
          rest = substr(rest, RSTART + k)
        } else {
          out = out substr(rest, 1, RSTART + RLENGTH)
          rest = substr(rest, RSTART + RLENGTH + 1)
        }
      }
      return out rest
    }
    # Match all GitHub prefixes in one leftmost-longest pass so a nested
    # ghp_/github_pat_ spelling receives a single mask, as the old sed rule did.
    function mask_github(s,    out, rest, m, keep) {
      out = ""; rest = s
      while (match(rest, "(github_pat_|ghp_|gho_|ghu_|ghs_|ghr_)[A-Za-z0-9_]+")) {
        m = substr(rest, RSTART, RLENGTH)
        keep = (substr(m, 1, 11) == "github_pat_" ? 11 : 4)
        out = out substr(rest, 1, RSTART - 1) substr(m, 1, keep) "***REDACTED***"
        rest = substr(rest, RSTART + RLENGTH)
      }
      return out rest
    }
    function provider_rules(s,    t) {
      t = mask_body(s, "sk-[A-Za-z0-9_-]+", 15, 16)
      t = mask_body(t, "(sk_live_|sk_test_|rk_live_|rk_test_)[A-Za-z0-9_-]+", 8, 9)
      t = mask_github(t)
      t = mask_body(t, "(AKIA|ASIA|ABIA|ACCA|A3T[A-Z0-9])[A-Z0-9]+", 4, 5)
      t = mask_body(t, "(xox[a-z]-|xapp-)[A-Za-z0-9_-]+", 5, 6)
      t = mask_body(t, "glpat-[A-Za-z0-9_-]+", 6, 7)
      return mask_google(t)
    }
    # A private-key block stays redacted until its matching end marker, and
    # to EOF when no end marker arrives. The range rule runs after the token
    # rules, so every line of the block becomes the exact public mask.
    function mask_pem(s) {
      if (pem_open) {
        if (match(s, /-----END[ A-Z0-9_-]*PRIVATE KEY/)) pem_open = 0
        return "***REDACTED PRIVATE KEY***"
      }
      # A range end is not matched on the line that opened it, so an end
      # marker on that line leaves the block open until a later one or EOF.
      if (match(s, /-----BEGIN[ A-Z0-9_-]*PRIVATE KEY/)) {
        pem_open = 1
        return "***REDACTED PRIVATE KEY***"
      }
      return s
    }
    { print mask_pem(provider_rules($0)) }
