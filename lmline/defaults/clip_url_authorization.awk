# Per-occurrence URL Authorization redaction for query values containing "=".
# Each "?Authorization" is examined independently: when its value position
# holds the non-secret "realm" key (case-insensitive "realm=" after the
# separators), the field is copied through untouched. Otherwise a value that
# contains "=" is masked to "?Authorization:***REDACTED***" preserving the
# original Authorization casing and the terminator (optionally escaped quote,
# shell separator, or end of line). Values without "=" are left for later
# stages. No marker round-trip is used; pasted shield text passes through.
{
  line = $0
  n = length(line)
  out = ""
  pos = 1
  sq = sprintf("%c", 39)
  dq = sprintf("%c", 34)
  bs = sprintf("%c", 92)
  while (pos <= n) {
    rest_low = tolower(substr(line, pos))
    rel = index(rest_low, "?authorization")
    if (rel == 0) {
      out = out substr(line, pos)
      break
    }
    qpos = pos + rel - 1
    out = out substr(line, pos, qpos - pos)
    r = qpos + 14
    i = r
    while (i <= n && substr(line, i, 1) ~ /^[[:space:]]$/) i++
    j = i
    while (j <= n && (substr(line, j, 1) == ":" || substr(line, j, 1) == "=")) j++
    is_realm = 0
    realm_end = 0
    if (j > i) {
      k = j
      while (k <= n && substr(line, k, 1) ~ /^[[:space:]]$/) k++
      if (tolower(substr(line, k, 6)) == "realm=") {
        is_realm = 1
        realm_end = k + 6 - 1
      }
    }
    if (is_realm) {
      out = out substr(line, qpos, realm_end - qpos + 1)
      pos = realm_end + 1
      continue
    }
    s = r
    while (s <= n && substr(line, s, 1) ~ /^[[:space:]]$/) s++
    if (s > n || !(substr(line, s, 1) == ":" || substr(line, s, 1) == "=")) {
      out = out substr(line, qpos, 14)
      pos = qpos + 14
      continue
    }
    s2 = s + 1
    while (s2 <= n && substr(line, s2, 1) ~ /^[[:space:]]$/) s2++
    p = s2
    while (p <= n && substr(line, p, 1) ~ /^[-A-Za-z0-9._~%+]$/ ) p++
    if (p > s2 && p <= n && substr(line, p, 1) ~ /^[[:space:]]$/) {
      vstart = p + 1
    } else {
      vstart = s2
    }
    cend = vstart
    while (cend <= n) {
      c = substr(line, cend, 1)
      if (c ~ /^[[:space:]]$/) break
      if (c == "&" || c == ";" || c == "," || c == dq || c == sq) break
      cend++
    }
    found = 0
    found_k = 0
    found_tstr = ""
    found_tlen = 0
    k = cend - 1
    while (k >= vstart + 1) {
      if (substr(line, k, 1) != "=") {
        k--
        continue
      }
      t = k + 1
      tstr = ""
      tlen = 0
      matched = 0
      if (t > n) {
        matched = 1
        tstr = ""
        tlen = 0
      } else {
        tc = substr(line, t, 1)
        if (tc == bs && t + 1 <= n && (substr(line, t + 1, 1) == dq || substr(line, t + 1, 1) == sq)) {
          tstr = substr(line, t, 2)
          tlen = 2
          matched = 1
        } else if (tc == dq || tc == sq) {
          tstr = tc
          tlen = 1
          matched = 1
        } else if (tc ~ /^[[:space:]]$/ || tc == ";" || tc == "," || tc == "&" || tc == "<" || tc == ">" || tc == "|") {
          tstr = tc
          tlen = 1
          matched = 1
        } else {
          matched = 0
        }
      }
      if (matched) {
        found = 1
        found_k = k
        found_tstr = tstr
        found_tlen = tlen
        break
      }
      k--
    }
    if (!found) {
      out = out substr(line, qpos, 14)
      pos = qpos + 14
      continue
    }
    auth_orig = substr(line, qpos + 1, 13)
    out = out "?" auth_orig ":***REDACTED***" found_tstr
    pos = found_k + 1 + found_tlen
  }
  print out
}
