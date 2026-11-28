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
    # A shell word is an ordered sequence of structural segments: plain runs,
    # the opening quote, body and escapes of a quoted piece, and any glued
    # suffix. Joining is decided by those segment kinds, never by the byte
    # before the next quote.
    function add_seg(text, begin, finish, colon, closer,    k) {
      k = ++seg_count
      seg_start[k] = begin
      seg_end[k] = finish
      seg_colon[k] = colon
      seg_close[k] = closer
      word_text = word_text text
    }
    # An opening quote continues a glued word when it forms an empty pair with
    # the next quote, or when its body starts with an escaped quote of the
    # same family. Single quotes require the escaped quote to close the piece.
    function quote_continues(s, i, q) {
      if (substr(s, i + 1, 1) == q) return 1
      if (substr(s, i + 1, 1) != "\\" || substr(s, i + 2, 1) != q) return 0
      return (q != sq || substr(s, i + 3, 1) == sq)
    }
    function parse_word(s, i,    c, n, q, begin, open, mark, last, closed, prev) {
      word_text = ""
      seg_count = 0
      n = length(s)
      while (i <= n) {
        c = substr(s, i, 1)
        if (c ~ /[[:space:]]/ || is_sep(c)) break
        if (c == "\"" || c == sq || (c == "$" && substr(s, i + 1, 1) == sq)) {
          if (seg_count > 0) {
            prev = seg_count
            q = (c == "$" ? "$" sq : c)
            if (!seg_close[prev] && !seg_colon[prev] && !quote_continues(s, i, q)) break
          }
          open = (c == "$" ? 2 : 1)
          q = (c == "$" ? "$" sq : c)
          add_seg(substr(s, i, open), i, i + open, 0, 0)
          i += open
          mark = i
          closed = 0
          while (i <= n) {
            c = substr(s, i, 1)
            if (c == "\\" && i < n) {
              if (i > mark) add_seg(substr(s, mark, i - mark), mark, i, 0, 0)
              add_seg(substr(s, i, 2), i, i + 2, 0, 0)
              i += 2
              mark = i
              continue
            }
            if (c == substr(q, length(q), 1)) {
              if (i > mark) add_seg(substr(s, mark, i - mark), mark, i, 0, 0)
              add_seg(c, i, i + 1, 0, 1)
              i++
              closed = 1
              break
            }
            i++
          }
          if (!closed && i > mark) add_seg(substr(s, mark, i - mark), mark, i, 0, 0)
          continue
        }
        begin = i
        last = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c ~ /[[:space:]]/ || is_sep(c) || c == "\"" || c == sq ||
              (c == "$" && substr(s, i + 1, 1) == sq)) break
          last = c
          i++
        }
        add_seg(substr(s, begin, i - begin), begin, i, (last == ":"), 0)
      }
      word_end = i
    }
    BEGIN {
      sq = sprintf("%c", 39)
      no_value = ",v,e,T,h,"
      rule_count = 0
      provider_mask = "@@LMLINE_REDACTED@@"
      pem_mask = "***REDACTED PRIVATE KEY***"
      pem_open = 0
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
    function append_value(mask, from,    j, value_text) {
      value_out = ""; value_end = from
      j = from
      while (j <= scan_n && substr(scan_s, j, 1) ~ /[[:space:]]/) {
        value_out = value_out substr(scan_s, j, 1); j++
      }
      if (j <= scan_n && !is_sep(substr(scan_s, j, 1)) &&
          (mask || substr(scan_s, j, 1) != "-")) {
        parse_word(scan_s, j)
        # Every segment of this word is part of the value; the last one ends
        # the span before any separator or next shell word.
        value_text = substr(scan_s, j, seg_end[seg_count] - j)
        if (mask) {
          value_out = value_out redact_value(value_text)
          scan_saw_cred = 1
        } else {
          value_out = value_out value_text
        }
        value_end = seg_end[seg_count]
      } else {
        value_end = j
      }
    }
    function scan(s, start,    i, c, out, w, k, name, eq, attached, has_eq, stub, j, pending, rest, tail, clen, orig_rule, cand, union_active, split_k, skey, qfound, sk, first) {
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
        for (sk = 1; sk <= seg_count && !qfound; sk++) {
          first = (sk == 1 ? seg_start[sk] + 1 : seg_start[sk])
          for (j = first; j < seg_end[sk]; j++) {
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
    # Provider-issued token shapes and PEM blocks are recognized after the
    # command-aware rules have emitted their text. Masking uses the token the
    # sed chain translates at its end, so the bytes reaching the caller stay
    # unchanged; only a token body is masked, never its issued prefix.
    function mask_body(s, re, keep, min_match,    out, rest, m, body) {
      out = ""; rest = s
      while (match(rest, re)) {
        m = substr(rest, RSTART, RLENGTH)
        body = substr(m, keep + 1)
        if (RLENGTH < min_match) {
          out = out substr(rest, 1, RSTART + RLENGTH - 1)
          rest = substr(rest, RSTART + RLENGTH)
        } else {
          out = out substr(rest, 1, RSTART - 1) substr(m, 1, keep) provider_mask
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
          out = out substr(rest, 1, RSTART - 1) "AIza" provider_mask
          rest = substr(rest, RSTART + k)
        } else {
          out = out substr(rest, 1, RSTART + RLENGTH)
          rest = substr(rest, RSTART + RLENGTH + 1)
        }
      }
      return out rest
    }
    function provider_rules(s,    t) {
      t = mask_body(s, "sk-[A-Za-z0-9_-]+", 15, 16)
      t = mask_body(t, "(sk_live_|sk_test_|rk_live_|rk_test_)[A-Za-z0-9_-]+", 8, 9)
      t = mask_body(t, "github_pat_[A-Za-z0-9_]+", 11, 12)
      t = mask_body(t, "(ghp_|gho_|ghu_|ghs_|ghr_)[A-Za-z0-9_]+", 4, 5)
      t = mask_body(t, "(AKIA|ASIA|ABIA|ACCA|A3T[A-Z0-9])[A-Z0-9]+", 4, 5)
      t = mask_body(t, "(xox[a-z]-|xapp-)[A-Za-z0-9_-]+", 5, 6)
      t = mask_body(t, "glpat-[A-Za-z0-9_-]+", 6, 7)
      return mask_google(t)
    }
    # The --password argument rules keep their original sed order: a bare
    # value, a double-quoted value, then a single-quoted value. Each prefix,
    # flag spelling and quote byte is emitted unchanged, and the body becomes
    # the internal token that the sed chain translates for the caller.
    function password_flag(s, i,    j) {
      j = i
      if (j <= length(s) && substr(s, j, 1) ~ /[[:space:]]/) j++
      if (tolower(substr(s, j, 10)) != "--password") return 0
      j += 10
      if (j > length(s) || substr(s, j, 1) !~ /[[:space:]]/) return 0
      while (j <= length(s) && substr(s, j, 1) ~ /[[:space:]]/) j++
      flag_end = j
      return 1
    }
    # A bare value is a run of word bytes or backslash-escaped pairs. Quotes
    # and shell separators end the run; an escaped pair is kept byte-exact.
    function password_bare(s,    out, i, n, j, c, seen) {
      out = ""; i = 1; n = length(s)
      while (i <= n) {
        if ((i == 1 || substr(s, i, 1) ~ /[[:space:]]/) && password_flag(s, i)) {
          j = flag_end; seen = 0
          while (j <= n) {
            c = substr(s, j, 1)
            if (c == "\\") {
              if (j + 1 > n) break
              j += 2; seen = 1; continue
            }
            if (c ~ /[[:space:]]/ || c == "\"" || c == sq ||
                c == ";" || c == "&" || c == "|" || c == "," ||
                c == "<" || c == ">") break
            j++; seen = 1
          }
          if (seen) {
            out = out substr(s, i, flag_end - i) provider_mask
            i = j
            continue
          }
        }
        out = out substr(s, i, 1); i++
      }
      return out
    }
    # A quoted value can hold spaces and separators. The double-quoted body
    # cannot hold either quote; the single-quoted body cannot hold a single
    # quote. When other is empty, no second character excludes the body.
    function password_quoted(s, quote, other,    out, i, n, j, c, end_quote, seen) {
      out = ""; i = 1; n = length(s)
      while (i <= n) {
        if ((i == 1 || substr(s, i, 1) ~ /[[:space:]]/) && password_flag(s, i)) {
          j = flag_end
          if (substr(s, j, 1) == quote) {
            end_quote = 0; seen = 0; j++
            while (j <= n) {
              c = substr(s, j, 1)
              if (c == quote) { end_quote = j; break }
              if (other != "" && c == other) break
              seen = 1; j++
            }
            if (end_quote && seen) {
              out = out substr(s, i, flag_end - i) quote provider_mask quote
              i = end_quote + 1
              continue
            }
          }
        }
        out = out substr(s, i, 1); i++
      }
      return out
    }
    function password_rules(s) {
      s = password_bare(s)
      s = password_quoted(s, "\"", sq)
      return password_quoted(s, sq, "")
    }
    # A private-key block stays redacted until its matching end marker, and
    # to EOF when no end marker arrives. The range rule runs after the token
    # rules, so every line of the block becomes the exact public mask.
    function mask_pem(s) {
      if (pem_open) {
        if (match(s, /-----END[ A-Z0-9_-]*PRIVATE KEY/)) pem_open = 0
        return pem_mask
      }
      # A range end is not matched on the line that opened it, so an end
      # marker on that line leaves the block open until a later one or EOF.
      if (match(s, /-----BEGIN[ A-Z0-9_-]*PRIVATE KEY/)) {
        pem_open = 1
        return pem_mask
      }
      return s
    }
    { print mask_pem(provider_rules(password_rules(process($0)))) }
