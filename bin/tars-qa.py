#!/usr/bin/env python3
"""tars-qa.py: turn a planner questions comment into a short chat message, and a short reply back into answers.

Use it to wire planner questions to whatever chat tool you like. Nothing in this repo calls it for you.

  parse            stdin: a `<!-- tars-questions v1 -->` comment body  -> JSON list of questions
  format REPO N T  stdin: questions JSON                               -> message text (<= ~1200 chars)
  reply            stdin: the owner's text                              -> JSON {issue, repo_hint, picks|free|error}
  resolve          stdin: {"questions":[...], "reply":{...}}            -> JSON {answers:[...]} or {error}

Pure text processing: no network, no files, no exec.
"""
import json, re, sys

LIMIT = 1200


def short_question(bold):
    q = re.sub(r"^\s*Question(?: for [^:]{1,40})?:\s*", "", bold.strip())
    m = re.match(r"(.{10,200}?\?)", q) or re.match(r"(.{10,200}?[.:])(\s|$)", q)
    q = m.group(1) if m else q
    return q if len(q) <= 180 else q[:177].rstrip() + "…"


def inline_options(text):
    """'(A) foo [recommended]; (B) bar; (C) baz' -> options (+ the letter marked recommended)."""
    found = list(re.finditer(r"\(([A-E])\)\s*", text))
    if len(found) < 2:
        return [], None
    opts, rec = [], None
    for i, m in enumerate(found):
        end = found[i + 1].start() if i + 1 < len(found) else len(text)
        t = text[m.end():end].strip().rstrip(";,.").strip()
        t = re.sub(r"\s*\bThen\b.*$", "", t, flags=re.S) if i == len(found) - 1 else t
        if re.search(r"\[recommended\]|\(recommended\)", t, re.I):
            rec = m.group(1)
            t = re.sub(r"\s*[\[(]recommended[\])]", "", t, flags=re.I).strip()
        opts.append({"letter": m.group(1), "text": t.rstrip(";,").strip()})
    return opts, rec


def split_options(line):
    parts = [p.strip() for p in re.split(r"\s+·\s+", line) if p.strip()]
    out = []
    for i, p in enumerate(parts):
        m = re.match(r"^\(?([A-Z])[\):.]\s*", p)
        letter = m.group(1) if m else chr(ord("A") + i)
        text = p[m.end():] if m else p
        out.append({"letter": letter, "text": text.strip()})
    return out


def rec_letter(rec, options):
    if not rec:
        return None
    m = re.match(r"^\s*(?:Option\s+)?\(?([A-Z])\b[\):.,]?", rec)
    letters = {o["letter"] for o in options}
    if m and m.group(1) in letters:
        return m.group(1)
    low = rec.lower()
    for o in options:
        head = o["text"].lower()[:28]
        if len(head) >= 12 and head in low:
            return o["letter"]
    return None


def parse(body):
    qs = []
    blocks = re.split(r"(?m)^(?=\d+\.\s+\*\*)", body)
    for b in blocks:
        m = re.match(r"(\d+)\.\s+\*\*(.+?)\*\*", b, re.S)
        if not m:
            continue
        opts_line = re.search(r"(?m)^\s*Options:\s*(.+)$", b)
        rec_line = re.search(r"(?m)^\s*Recommendation:\s*(.+)$", b)
        options = split_options(opts_line.group(1)) if opts_line else []
        rec = rec_line.group(1).strip() if rec_line else ""
        rec_l = rec_letter(rec, options)
        if not options:   # the planner sometimes writes the choices inline: "pick: (A) …; (B) …; (C) …"
            options, inl = inline_options(rec)
            rec_l = inl or rec_letter(rec, options)
        qs.append({"n": int(m.group(1)), "q": short_question(m.group(2)), "options": options,
                   "rec": rec_l, "rec_text": rec[:160], "rec_full": rec})
    return qs


def fmt(repo, n, title, qs):
    name = repo.split("/")[-1]
    head = f"{name} #{n} ({title[:50]}) needs your answer:"
    tail = (f"Reply '{n} A'" if len(qs) == 1 else f"Reply '{n} 1A 2B'") + f", '{n} ok' for all ★, or '{n} <your words>'."
    for width in (110, 80, 55, 35):
        lines = [head]
        for q in qs:
            lines.append(f"{q['n']}) {q['q']}" if len(qs) > 1 else q["q"])
            for o in q["options"]:
                star = " ★" if q.get("rec") == o["letter"] else ""
                t = o["text"] if len(o["text"]) <= width else o["text"][: width - 1].rstrip() + "…"
                lines.append(f"  {o['letter']}: {t}{star}")
            if not q["options"] and q.get("rec_text"):
                lines.append(f"  Recommended: {q['rec_text'][:width]}")
        lines.append("★ = recommended. " + tail)
        text = "\n".join(lines)
        if len(text) <= LIMIT:
            return text
    return text[: LIMIT - 1] + "…"


def reply(text):
    t = text.strip()
    m = re.match(r"^(?:([A-Za-z0-9_.-]+)#)?#?(\d{1,6})\b[\s,:.-]*(.*)$", t, re.S)
    if not m:
        return {"error": "no_issue"}
    hint, issue, rest = m.group(1), int(m.group(2)), m.group(3).strip()
    if not rest:
        return {"issue": issue, "repo_hint": hint, "error": "empty"}
    if re.fullmatch(r"(ok|okay|yes|y|rec|recommended|accept|go)[.!]?", rest, re.I):
        return {"issue": issue, "repo_hint": hint, "accept_recommended": True}
    single = re.fullmatch(r"\(?([A-Za-z])\)?[.!]?", rest)
    if single:
        return {"issue": issue, "repo_hint": hint, "picks": [{"q": None, "letter": single.group(1).upper()}]}
    pairs = re.findall(r"(\d+)\s*[:.)]?\s*([A-Za-z])\b", rest)
    leftover = re.sub(r"(\d+)\s*[:.)]?\s*([A-Za-z])\b", "", rest)
    if pairs and not re.search(r"[A-Za-z0-9]", leftover):
        return {"issue": issue, "repo_hint": hint, "picks": [{"q": int(a), "letter": b.upper()} for a, b in pairs]}
    return {"issue": issue, "repo_hint": hint, "free": rest}


def resolve(data):
    qs, r = data["questions"], data["reply"]
    if "free" in r:
        return {"free": r["free"]}
    if r.get("accept_recommended"):
        answers = []
        for q in qs:
            opt = next((o for o in q["options"] if o["letter"] == q.get("rec")), None)
            if opt:
                answers.append({"n": q["n"], "q": q["q"], "letter": opt["letter"], "option": opt["text"]})
            elif q.get("rec_full"):
                answers.append({"n": q["n"], "q": q["q"], "letter": "★", "option": "Accept the planner's recommendation: " + q["rec_full"]})
            else:
                return {"error": f"Question {q['n']} of #{r['issue']} has no recommendation to accept. Reply with a letter or your words."}
        return {"answers": answers, "missing": []}
    picks = r["picks"]
    if len(picks) == 1 and picks[0]["q"] is None:
        if len(qs) != 1:
            return {"error": f"#{r['issue']} has {len(qs)} questions. Reply like '{r['issue']} 1A 2B'."}
        picks = [{"q": qs[0]["n"], "letter": picks[0]["letter"]}]
    byn = {q["n"]: q for q in qs}
    answers = []
    for p in picks:
        q = byn.get(p["q"])
        if not q:
            return {"error": f"#{r['issue']} has no question {p['q']}."}
        opt = next((o for o in q["options"] if o["letter"] == p["letter"]), None)
        if not opt:
            return {"error": f"Question {p['q']} of #{r['issue']} has no option {p['letter']} (options: {', '.join(o['letter'] for o in q['options']) or 'none'})."}
        answers.append({"n": q["n"], "q": q["q"], "letter": opt["letter"], "option": opt["text"]})
    missing = [q["n"] for q in qs if q["n"] not in {a["n"] for a in answers}]
    return {"answers": answers, "missing": missing}


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    data = sys.stdin.read()
    if cmd == "parse":
        out = parse(data)
    elif cmd == "format":
        out = fmt(sys.argv[2], sys.argv[3], sys.argv[4], json.loads(data))
        print(out)
        return
    elif cmd == "reply":
        out = reply(data)
    elif cmd == "resolve":
        out = resolve(json.loads(data))
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    print(json.dumps(out))


if __name__ == "__main__":
    main()
