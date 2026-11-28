    function is_sep(c) {
      return c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">"
    }
    function redact_value(v) {
      if (substr(v, 1, 2) == "$" sq && substr(v, length(v), 1) == sq)
        return "$" sq "***REDACTED***" sq
      if (substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"")
        return "\"***REDACTED***\""
      if (substr(v, 1, 1) == sq && substr(v, length(v), 1) == sq)
        return sq "***REDACTED***" sq
      return "***REDACTED***"
    }
    # A new segment that starts immediately after a previous quoted segment
    # (preceding byte is a quote) or after a pass:-style prefix (preceding
    # is a colon) continues the same shell word, so adjacent pieces mask
    # together. This joins adjacent double, single and ANSI-C pieces as well
    # as pass:-prefixed ones. The after-quote check below keeps the
    # nested-command case where a closing outer quote is followed by an
    # adjacent opening quote; a quote followed by a plain glued suffix with
    # no preceding quote or colon still closes the word (seq 461).
    function is_adjacent(s, i, c,    prev, nxt) {
      prev = (i > 1 ? substr(s, i - 1, 1) : "")
      if (prev == "\"" || prev == sq || prev == ":") return 1
      if (c == "\"") {
        nxt = substr(s, i + 1, 1)
        if (nxt == "\"") return 1
        if (nxt == "\\" && substr(s, i + 2, 1) == "\"") return 1
        return 0
      }
      if (c == sq) {
        nxt = substr(s, i + 1, 1)
        if (nxt == sq) return 1
        if (nxt == "\\" && substr(s, i + 2, 1) == sq && substr(s, i + 3, 1) == sq) return 1
        return 0
      }
      return 0
    }
    function parse_word(s, i,    c, out, n, q) {
      out = ""
      n = length(s)
      while (i <= n) {
        c = substr(s, i, 1)
        if (c ~ /[[:space:]]/ || is_sep(c)) break
        if (c == "\"" || c == sq || (c == "$" && substr(s, i + 1, 1) == sq)) {
          # A quote after glued content continues the same word when the new
          # segment starts immediately after a previous quoted segment or a
          # pass:-style prefix; otherwise only an immediately adjacent quote
          # of the same kind continues it. A quote followed by a plain glued
          # suffix with no preceding quote or colon still closes the word so
          # scan emits the value separately and the suffix survives.
          if (out != "" && !is_adjacent(s, i, (c == "$" ? "$" : c))) break
          q = c
          if (q == "$") { out = out "$"; i++; q = sq }
          out = out q; i++
          while (i <= n) {
            c = substr(s, i, 1)
            out = out c; i++
            if (c == "\\" && i <= n) { out = out substr(s, i, 1); i++; continue }
            if (c == q) break
          }
          continue
        }
        if (c == "\"" || c == sq || (c == "$" && substr(s, i + 1, 1) == sq)) break
        out = out c; i++
      }
      word_text = out
      word_end = i
    }
    BEGIN {
      sq = sprintf("%c", 39)
      no_value = ",v,e,T,h,"
      rule_count = 0
      rows = split(credential_spec, rule_rows, "[|]")
      for (r = 1; r <= rows; r++) {
        if (rule_rows[r] == "") continue
        fields = split(rule_rows[r], cols, ":")
        for (pad = fields + 1; pad <= 4; pad++) cols[pad] = ""
        rule_count++
        rule_cmd[rule_count] = tolower(cols[1])
        rule_cred[rule_count] = "," cols[2] ","
        rule_keep[rule_count] = "," cols[3] ","
        rule_pos[rule_count] = "," tolower(cols[4]) ","
        cred_n[rule_count] = split(cols[2], tmp_flags, ",")
        for (j = 1; j <= cred_n[rule_count]; j++) cred_f[rule_count, j] = tmp_flags[j]
        keep_n[rule_count] = split(cols[3], tmp_flags, ",")
        for (j = 1; j <= keep_n[rule_count]; j++) keep_f[rule_count, j] = tmp_flags[j]
      }
    }
    function has_flag(list, flag) {
      return index(list, "," flag ",") > 0
    }
    # A command phrase in the policy marks a boundary: process() can re-enter
    # with the rule for that command instead of applying the outer rule further.
    # The matched rule id is kept in cmd_rule for the union decision.
    function command_at(pos,    ci, clen, best, best_rule, before, after) {
      best = 0; best_rule = 0
      for (ci = 1; ci <= rule_count; ci++) {
        if (rule_cred[ci] == ",," && rule_pos[ci] == ",,") continue
        clen = length(rule_cmd[ci])
        if (clen <= best || substr(line_low, pos, clen) != rule_cmd[ci]) continue
        before = pos > 1 ? substr(line_text, pos - 1, 1) : ""
        after = substr(line_text, pos + clen, 1)
        if ((pos == 1 || is_before(before) || before == sq) &&
            (after == "" || is_after(after) || after == sq)) { best = clen; best_rule = ci }
      }
      cmd_rule = best_rule
      return best
    }
    # A command phrase that appears before the active rule spent a credential
    # is an operand, not a nested command. Join it in a bounded union that
    # holds the active flags plus the candidate credential flags and both
    # positional key sets until a shell separator. Each later distinct policy
    # command merges into the same union; a rule already merged is skipped so
    # the union stays bounded by the policy size and the scan stays linear.
    function build_union(active, cand,    j) {
      union_idx = rule_count + 1
      for (j = 1; j <= rule_count; j++) delete union_seen[union_idx SUBSEP j]
      cred_n[union_idx] = 0
      for (j = 1; j <= cred_n[active]; j++) {
        cred_n[union_idx]++
        cred_f[union_idx, cred_n[union_idx]] = cred_f[active, j]
      }
      keep_n[union_idx] = 0
      for (j = 1; j <= keep_n[active]; j++) {
        keep_n[union_idx]++
        keep_f[union_idx, keep_n[union_idx]] = keep_f[active, j]
      }
      rule_pos[union_idx] = rule_pos[active]
      union_seen[union_idx SUBSEP active] = 1
      if (cand != active) {
        extend_union(cand)
        union_seen[union_idx SUBSEP cand] = 1
      }
    }
    # Merge one more distinct policy command into the active union. The
    # caller checks union_seen first so each rule is added at most once.
    function extend_union(cand,    j) {
      for (j = 1; j <= cred_n[cand]; j++) {
        cred_n[union_idx]++
        cred_f[union_idx, cred_n[union_idx]] = cred_f[cand, j]
      }
      for (j = 1; j <= keep_n[cand]; j++) {
        keep_n[union_idx]++
        keep_f[union_idx, keep_n[union_idx]] = keep_f[cand, j]
      }
      rule_pos[union_idx] = rule_pos[union_idx] substr(rule_pos[cand], 2)
    }
    function match_long(name,    j, f, best) {
      matched_flag = ""; matched_kind = ""; best = 0
      for (j = 1; j <= cred_n[cur_rule]; j++) {
        f = cred_f[cur_rule, j]
        if (f != "" && tolower(f) == tolower(name) && length(f) > best) {
          best = length(f); matched_flag = f; matched_kind = "cred"
        }
      }
      for (j = 1; j <= keep_n[cur_rule]; j++) {
        f = keep_f[cur_rule, j]
        if (f != "" && tolower(f) == tolower(name) && length(f) > best) {
          best = length(f); matched_flag = f; matched_kind = "keep"
        }
      }
    }
    # Short flags are case-sensitive; longer names match case-insensitively.
    # The longest policy flag wins, so -passin is not split into -pass plus data.
    function match_at(name, from,    j, f, cand, best) {
      matched_flag = ""; matched_kind = ""; best = 0
      for (j = 1; j <= cred_n[cur_rule]; j++) {
        f = cred_f[cur_rule, j]
        cand = substr(name, from, length(f))
        if (f != "" && ((length(f) == 1 && cand == f) ||
                        (length(f) > 1 && tolower(cand) == tolower(f))) &&
            length(f) > best) {
          best = length(f); matched_flag = f; matched_kind = "cred"
        }
      }
      for (j = 1; j <= keep_n[cur_rule]; j++) {
        f = keep_f[cur_rule, j]
        cand = substr(name, from, length(f))
        if (f != "" && ((length(f) == 1 && cand == f) ||
                        (length(f) > 1 && tolower(cand) == tolower(f))) &&
            length(f) > best) {
          best = length(f); matched_flag = f; matched_kind = "keep"
        }
      }
    }
    # Consume one following word, keeping whitespace and separators byte-exact.
    # A preserved flag does not swallow the next flag as its value.
    function append_value(mask, from,    j) {
      value_out = ""; value_end = from
      j = from
      while (j <= scan_n && substr(scan_s, j, 1) ~ /[[:space:]]/) {
        value_out = value_out substr(scan_s, j, 1); j++
      }
      if (j <= scan_n && !is_sep(substr(scan_s, j, 1)) &&
          (mask || substr(scan_s, j, 1) != "-")) {
        parse_word(scan_s, j)
        if (mask) {
          value_out = value_out redact_value(word_text)
          scan_saw_cred = 1
        } else {
          value_out = value_out word_text
        }
        value_end = word_end
      } else {
        value_end = j
      }
    }
    function scan(s, start,    i, c, out, w, k, name, eq, attached, has_eq, stub, j, pending, rest, tail, clen, orig_rule, cand, union_active, split_k, skey, qfound) {
      scan_s = s; scan_n = length(s)
      out = ""; i = start; scan_end = scan_n + 1
      scan_saw_cred = 0
      union_active = 0
      split_k = 0
      orig_rule = cur_rule
      while (i <= scan_n) {
        c = substr(s, i, 1)
        if (c ~ /[[:space:]]/) { out = out c; i++; continue }
        if (i > start && command_at(i) > 0) {
          cand = cmd_rule
          if (!union_active) {
            if (scan_saw_cred) {
              scan_end = i; return out
            }
            build_union(orig_rule, cand)
            union_active = 1
            cur_rule = union_idx
          } else {
            skey = union_idx SUBSEP cand
            if (!union_seen[skey]) {
              extend_union(cand)
              union_seen[skey] = 1
            }
          }
        }
        if (is_sep(c)) { out = out c; scan_end = i + 1; return out }
        # The closing quote of a split quoted word is a single delimiter;
        # emitting it alone keeps the bytes after the word scannable.
        if (union_active && split_k > 0 && i == split_k - 1 && (c == "\"" || c == sq)) {
          out = out c; i++; split_k = 0; continue
        }
        parse_word(s, i)
        w = word_text; k = word_end
        # A quoted word can contain a whole command line; stop inside it so
        # process() can match the nested command with its own policy row.
        # Before any credential is spent the candidate is an operand: emit
        # only the prefix, join the union and keep scanning inside the
        # quoted word so its credential flags are redacted under the union.
        # Later quoted candidates merge into the same union the same way.
        qfound = 0
        for (j = i + 1; j < k; j++) {
          if (command_at(j) > 0) {
            cand = cmd_rule
            if (!union_active) {
              if (scan_saw_cred) {
                out = out substr(s, i, j - i); scan_end = j; return out
              }
              out = out substr(s, i, j - i)
              build_union(orig_rule, cand)
              union_active = 1
              cur_rule = union_idx
              split_k = k
              i = j
              qfound = 1
              break
            } else {
              skey = union_idx SUBSEP cand
              if (!union_seen[skey]) {
                extend_union(cand)
                union_seen[skey] = 1
              }
              out = out substr(s, i, j - i)
              if (split_k == 0) split_k = k
              i = j
              qfound = 1
              break
            }
          }
        }
        if (qfound) continue
        if (w == "--help" || w == "--version") { out = out w; i = k; continue }
        # Bare operands (a registry, a key name, a filename) are copied, not
        # treated as the end of the command. Later arguments still get scanned.
        if (substr(w, 1, 1) != "-" && has_flag(rule_pos[cur_rule], tolower(w))) {
          append_value(1, k)
          out = out w value_out
          i = value_end
          continue
        }
        if (substr(w, 1, 2) == "--") {
          name = substr(w, 3)
          eq = index(name, "=")
          if (eq > 0) {
            attached = substr(name, eq + 1); name = substr(name, 1, eq - 1); has_eq = 1
          } else {
            attached = ""; has_eq = 0
          }
          match_long(name)
          if (matched_flag != "") {
            stub = "--" name (has_eq ? "=" : "")
            if (attached != "") {
              if (matched_kind == "cred") {
                out = out stub redact_value(attached)
                scan_saw_cred = 1
              } else {
                out = out stub attached
              }
              i = k
              continue
            }
            append_value(matched_kind == "cred", k)
            out = out stub value_out
                        i = value_end
            continue
          }
          out = out w; i = k; continue
        }
        if (substr(w, 1, 1) == "-" && length(w) > 1) {
          name = substr(w, 2)
          eq = index(name, "=")
          if (eq > 0) { tail = substr(name, eq + 1); name = substr(name, 1, eq - 1) }
          else tail = ""
          j = 1; pending = 1
          while (j <= length(name)) {
            match_at(name, j)
            if (matched_flag != "") {
              out = out "-" substr(name, pending, j - pending) substr(name, j, length(matched_flag))
              pending = j + length(matched_flag)
              rest = substr(name, pending)
              if (rest != "" || tail != "") {
                if (matched_kind == "cred") {
                  out = out (rest != "" ? "" : "=") redact_value(rest tail)
                  scan_saw_cred = 1
                } else {
                  out = out (rest != "" ? "" : "=") rest tail
                }
                i = k
                break
              }
              append_value(matched_kind == "cred", k)
              out = out value_out
                            i = value_end
              break
            }
            if (has_flag(no_value, substr(name, j, 1))) { j++; continue }
            out = out "-" substr(name, pending)
            if (tail != "") out = out "=" tail
            i = k
            break
          }
          if (j > length(name)) { out = out "-" substr(name, pending); i = k }
          continue
        }
        out = out w; i = k
      }
      return out
    }
    function is_before(c) {
      return (c ~ /[[:space:]]/ || c == ";" || c == "," || c == "&" || c == "|" ||
              c == "(" || c == "/" || c == "=" || c == "\"")
    }
    function is_after(c) {
      return (c ~ /[[:space:]]/ || c == ";" || c == "," || c == "&" || c == "|" ||
              c == ")" || c == "/" || c == "=" || c == "\"")
    }
    # Match whole command phrases, longest first, then scan only their tail.
    function process(s,    out, low, n, i, ci, clen, best, best_rule, before, after, seg) {
      out = ""
      line_text = s; line_low = tolower(s)
      low = line_low
      n = length(s)
      i = 1
      while (i <= n) {
        best = 0; best_rule = 0
        for (ci = 1; ci <= rule_count; ci++) {
          clen = length(rule_cmd[ci])
          if (clen <= best || substr(low, i, clen) != rule_cmd[ci]) continue
          before = i > 1 ? substr(s, i - 1, 1) : ""
          after = substr(s, i + clen, 1)
          if ((i == 1 || is_before(before) || before == sq) &&
              (after == "" || is_after(after) || after == sq)) {
            best = clen; best_rule = ci
          }
        }
        if (best == 0) { out = out substr(s, i, 1); i++; continue }
        out = out substr(s, i, best)
        cur_rule = best_rule
        seg = scan(s, i + best)
        out = out seg
        i = scan_end
      }
      return out
    }
    { print process($0) }
