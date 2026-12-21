"use client";

import { useEffect, useRef, useState } from "react";

type Stage = "decision" | "category" | "answer" | "completed";
type FinaleState = {
  stage: Stage;
  balance_cents: number;
  game_mode: "official" | "replay";
  decision: "cash_out" | "risk" | null;
  stake_cents: number;
  category: string | null;
  categories: string[];
  question: string | null;
  correct: boolean | null;
  answer: string | null;
};
type Action = "state" | "decision" | "category" | "answer";
const money = (cents: number) => `$${(cents / 100).toFixed(2)}`;

async function request(action: Action, value?: string, signal?: AbortSignal): Promise<FinaleState> {
  const response = await fetch("/api/christmas/finale", {
    method: "POST",
    credentials: "same-origin",
    cache: "no-store",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action, value }),
    signal,
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error || "Unable to access your saved finale.");
  if (!["decision", "category", "answer", "completed"].includes(data.stage)
      || !Number.isInteger(data.balance_cents)
      || !Number.isInteger(data.stake_cents)
      || !["official", "replay"].includes(data.game_mode)) {
    throw new Error("Unable to read the saved finale.");
  }
  return data;
}

export default function Finale({ onBalance }: { onBalance: (cents: number) => void }) {
  const [game, setGame] = useState<FinaleState | null>(null);
  const [choice, setChoice] = useState<"cash_out" | "risk" | null>(null);
  const [category, setCategory] = useState("");
  const [answer, setAnswer] = useState("");
  const [busy, setBusy] = useState(true);
  const [error, setError] = useState("");
  const [animate, setAnimate] = useState(false);
  const locked = useRef(false);
  useEffect(() => {
    const controller = new AbortController();
    async function load() {
      try {
        const data = await request("state", undefined, controller.signal);
        if (controller.signal.aborted) return;
        setGame(data);
        onBalance(data.balance_cents);
      } catch (e) {
        if (!controller.signal.aborted) setError(e instanceof Error ? e.message : "Unable to load the finale.");
      } finally {
        if (!controller.signal.aborted) setBusy(false);
      }
    }
    void load();
    return () => controller.abort();
  }, [onBalance]);

  async function submit(action: Action, value?: string) {
    if (locked.current || busy || error) return;
    locked.current = true;
    setBusy(true);
    try {
      const data = await request(action, value);
      setAnimate(data.stage === "completed" && game?.stage !== "completed");
      setGame(data);
      onBalance(data.balance_cents);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Unable to confirm your choice.");
    } finally {
      locked.current = false;
      setBusy(false);
    }
  }
  const disabled = busy || Boolean(error);
  const replay = game?.game_mode === "replay";
  const label = replay ? "FINAL SCORE" : "YOUR CHRISTMAS PRESENT";
  return <section className="cc-panel cc-finale" aria-busy={busy}>
    {error && <div className="cc-error" role="alert">
      <p>{error}</p><button type="button" className="cc-secondary" onClick={() => window.location.reload()}>Reload saved progress</button>
    </div>}
    {!game ? <p role="status">{error ? "Your choices are saved on the server." : "Loading your finale…"}</p> :
      game.stage === "decision" ? <>
        <div className="cc-date">FIVE ROUNDS COMPLETE</div>
        <h1>One last surprise…</h1>
        <div className="cc-prize"><small>{replay ? "CURRENT SCORE" : "YOU HAVE EARNED"}</small><strong>{money(game.stake_cents)}</strong></div>
        <h2>Double or Nothing</h2>
        <p>Keep what you have earned, or risk it all on one final question. A correct answer doubles your {replay ? "score" : "money"}. A wrong answer leaves you with nothing.</p>
        <div className="cc-finale-decisions" role="group" aria-label="Choose whether to cash out or risk your winnings">
          <button type="button" className="cc-finale-choice" aria-pressed={choice === "cash_out"} disabled={disabled} onClick={() => setChoice("cash_out")}>
            <span>Cash out</span><strong>{money(game.stake_cents)}</strong>
          </button>
          <button type="button" className="cc-finale-choice cc-risk" aria-pressed={choice === "risk"} disabled={disabled} onClick={() => setChoice("risk")}>
            <span>Double or Nothing</span><strong>{money(game.stake_cents * 2)}</strong>
          </button>
        </div>
        <p className="cc-muted">Your decision is final once confirmed.</p>
        <button className="cc-primary" disabled={disabled || !choice} onClick={() => choice && void submit("decision", choice)}>{choice === "cash_out" ? "Confirm cash out" : choice === "risk" ? "Confirm Double or Nothing" : "Confirm decision"}</button>
      </> : game.stage === "category" ? <>
        <div className="cc-date">DOUBLE OR NOTHING</div><h1>You must choose, but choose wisely</h1>
        <p>Choose one category. The question will only be revealed after you lock it in.</p>
        <div className="cc-finale-categories" role="group" aria-label="Choose a category">
          {game.categories.map(name => <button type="button" key={name} className="cc-category" aria-pressed={category === name} disabled={disabled} onClick={() => setCategory(name)}>{name}</button>)}
        </div>
        <button className="cc-primary" disabled={disabled || !category} onClick={() => void submit("category", category)}>Lock in category</button>
      </> : game.stage === "answer" ? <>
        <div className="cc-date">DOUBLE OR NOTHING · {game.category}</div>
        <h1>{money(game.stake_cents * 2)} question</h1>
        <h2>{game.question}</h2>
        <p className="cc-muted">One answer. No second attempts.</p>
        <form onSubmit={e => { e.preventDefault(); if (answer.trim()) void submit("answer", answer.trim()); }}>
          <input className="cc-input" aria-label="Your final answer" placeholder="Your answer" maxLength={200} autoComplete="off" value={answer} disabled={disabled} onChange={e => setAnswer(e.target.value)} />
          <button className="cc-primary" disabled={disabled || !answer.trim()}>Lock in answer</button>
        </form>
      </> : <>
        <div className="cc-date">{replay ? "PRACTICE COMPLETE" : "CHRISTMAS CHALLENGE COMPLETE"}</div>
        <h1>{game.decision === "cash_out" ? "All done!" : game.correct ? "You doubled it!" : "Not quite!"}</h1>
        {game.decision === "risk" && <div className={`cc-feedback ${game.correct ? "cc-good" : "cc-bad"}`} role="status"><strong>{game.correct ? "Correct!" : "Incorrect"}</strong><p>Answer: {game.answer}</p></div>}
        <div className="cc-prize cc-finale-total"><small>{label}</small><FinalAmount key={game.balance_cents} from={animate ? game.stake_cents : game.balance_cents} to={game.balance_cents}/></div>
        <p>{replay ? "Thanks for playing! Practice scores do not earn a cash prize." : "Merry Christmas!"}</p>
        <p className="cc-muted">Your result has been saved.</p>
      </>}
    {busy && game && <p className="cc-muted" role="status">Saving your progress…</p>}
  </section>;
}

function FinalAmount({ from, to }: { from: number; to: number }) {
  const [shown, setShown] = useState(from);
  useEffect(() => {
    if (from === to || window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      const frame = requestAnimationFrame(() => setShown(to));
      return () => cancelAnimationFrame(frame);
    }
    let frame = 0;
    const started = performance.now();
    let lastUpdate = -100;
    const step = (now: number) => {
      const t = Math.min(1, (now - started) / 1400);
      if (t >= 1 || now - started - lastUpdate >= 90) {
        lastUpdate = now - started;
        setShown(Math.round(from + (to - from) * (1 - Math.pow(1 - t, 3))));
      }
      if (t < 1) frame = requestAnimationFrame(step);
    };
    frame = requestAnimationFrame(step);
    return () => cancelAnimationFrame(frame);
  }, [from, to]);
  return <strong aria-label={money(to)} className="cc-final-rolling"><span aria-hidden="true">{Array.from(money(shown)).map((char, i) => /[0-9]/.test(char)
    ? <span className="cc-digit-window" key={i}><span className={shown !== to ? "cc-digit-roll" : ""} key={char}>{char}</span></span>
    : <span key={i}>{char}</span>)}</span></strong>;
}
