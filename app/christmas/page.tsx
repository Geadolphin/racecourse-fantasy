"use client";
import { useCallback, useEffect, useRef, useState } from "react";
import Gameplay from "./Gameplay";
import Finale from "./Finale";
const rounds = ["Your Favourite Things", "The Puzzle Room", "How Well Do You Know Your Family?", "The Mastermind", "The Final Gauntlet"];
type GameState = {
  authenticated: true;
  status: string;
  balance_cents: number;
  current_round: number | null;
  completed_challenges: number;
  total_challenges: number;
};
const money = (cents: number) => `$${(cents / 100).toFixed(2)}`;
function Balance({ cents }: { cents: number }) {
  const [shown,setShown] = useState(cents);
  const last = useRef(cents);
  useEffect(() => {
    const from = last.current; const start = performance.now(); let frame = 0;
    const tick = (now: number) => { const t = Math.min(1,(now-start)/1100); const v = Math.round(from+(cents-from)*(1-Math.pow(1-t,3))); last.current=v; setShown(v); if(t<1) frame=requestAnimationFrame(tick); };
    frame=requestAnimationFrame(tick); return () => cancelAnimationFrame(frame);
  },[cents]);
  return <strong>{money(shown)}</strong>;
}
export default function ChristmasPage() {
  const [screen, setScreen] = useState<"welcome" | "rules" | "roadmap" | "gameplay" | "finale">("welcome");
  const [game, setGame] = useState<GameState | null>(null);
  const [load, setLoad] = useState<"loading" | "denied" | "error" | "ready">("loading");
  const [saving, setSaving] = useState(false);
  const [navigationError, setNavigationError] = useState("");
  const pending = useRef(false);
  const onBalance = useCallback((balance_cents: number) => setGame(g => g ? {...g,balance_cents} : g), []);
  const [reviewRules, setReviewRules] = useState(false);
  async function navigate(action: "start" | "continue" | "back") {
    if (pending.current) return;
    pending.current = true;
    setSaving(true);
    setNavigationError("");
    try {
      const response = await fetch("/api/christmas/navigation", {
        method: "POST", credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action }),
      });
      if (response.status === 401) { setLoad("denied"); return; }
      if (response.status === 409) { window.location.reload(); return; }
      if (!response.ok) throw new Error("Unable to save progress");
      const data = await response.json();
      if (!["welcome", "rules", "playing"].includes(data.status)) throw new Error("Unexpected game status");
      setGame(previous => previous ? { ...previous, status: data.status } : previous);
      setScreen(data.status === "welcome" ? "welcome" : data.status === "rules" ? "rules" : "roadmap");
    } catch {
      setNavigationError("Unable to confirm saved progress. Please try again or refresh.");
    } finally {
      pending.current = false;
      setSaving(false);
    }
  }
  useEffect(() => {
    const controller = new AbortController();
    async function initialize() {
      try {
        const response = await fetch("/api/christmas/state", {
          cache: "no-store", credentials: "same-origin", signal: controller.signal,
        });
        if (controller.signal.aborted) return;
        if (response.status === 401) { setLoad("denied"); return; }
        if (!response.ok) throw new Error("Unable to load progress");
        const data: GameState = await response.json();
        if (controller.signal.aborted) return;
        if (data.authenticated !== true) { setLoad("denied"); return; }
        setGame(data);
        setScreen(data.status === "welcome" ? "welcome" : data.status === "rules" ? "rules" : (data.status === "finale" || data.status === "completed" || (data.total_challenges === 16 && data.completed_challenges === 16)) ? "finale" : "roadmap");
        setLoad("ready");
      } catch {
        if (!controller.signal.aborted) setLoad("error");
      }
    }
    void initialize();
    return () => controller.abort();
  }, []);
  if (load !== "ready" || !game) return <main className="cc-main">
    <header className="cc-header">THE CHRISTMAS CHALLENGE</header>
    <section className="cc-panel cc-welcome" aria-live="polite">
      <h1>{load === "denied" ? "Private challenge" : load === "error" ? "Unable to load" : "Loading…"}</h1>
      <p>{load === "denied" ? "Scan your Christmas QR code to access your challenge." : load === "error" ? "Your progress is safe. Please try again." : "Getting your challenge ready."}</p>
      {load === "error" && <button className="cc-primary" onClick={() => window.location.reload()}>Try again</button>}
    </section>
  </main>;
  const completedRounds = game.current_round === null ? 5 : Math.max(0, game.current_round - 1);
  return <main className="cc-main">
    <header className="cc-header"><span>THE CHRISTMAS CHALLENGE</span>{screen !== "welcome" && <div className="cc-balance"><small>WINNINGS</small><Balance cents={game.balance_cents}/></div>}</header>
    {screen === "welcome" && <section className="cc-panel cc-welcome">
      <div className="cc-date">25 DECEMBER 2026</div>
      <svg className="cc-gift" viewBox="0 0 100 100" fill="none" aria-hidden="true"><rect x="17" y="40" width="66" height="46" rx="4" fill="#234b3b"/><rect x="11" y="29" width="78" height="17" rx="3" fill="#234b3b"/><path d="M50 29V86" stroke="#d9b978" strokeWidth="9"/><path d="M50 29C18 30 22 3 37 13L50 29ZM50 29C82 30 78 3 63 13L50 29Z" stroke="#a3443e" strokeWidth="5" strokeLinejoin="round"/></svg>
      <h1>Merry Christmas!</h1><p>This year, you&apos;ll have to earn your present.</p>
      <div className="cc-prize"><small>AVAILABLE TO WIN</small><strong>$30.00</strong></div>
      <p className="cc-muted">5 rounds · 16 challenges</p><button className="cc-primary" disabled={saving} onClick={() => void navigate("start")}>Let&apos;s play</button>
    </section>}
    {screen === "rules" && <section className="cc-panel"><div className="cc-date">BEFORE YOU BEGIN</div><h1>How to play</h1><div className="cc-rules">
      <p><strong>Earn your present.</strong> Complete five rounds worth up to $6 each. Rewards are added to your winnings as you earn them.</p>
      <p><strong>Make every attempt count.</strong> In rounds 1, 2 and 4, a failed attempt costs 25% of your current winnings, rounded to the nearest 25 cents. A first failure requires a fresh second attempt. A second failure forfeits the challenge reward.</p>
      <p><strong>Special rounds.</strong> Round 3 pays for correct answers individually. Round 5 gives you one attempt per challenge, with no deductions for failure.</p>
      <p><strong>No skipping.</strong> Each challenge must be completed before moving on. Instructions and rewards will be shown before each challenge.</p>
    </div><button className="cc-primary" disabled={saving} onClick={() => { if (reviewRules) { setReviewRules(false); setScreen("roadmap"); } else void navigate("continue"); }}>{reviewRules ? "Return to roadmap" : "Continue"}</button>{!reviewRules && <button className="cc-secondary" disabled={saving} onClick={() => void navigate("back")}>Back</button>}</section>}
    {screen === "roadmap" && <section className="cc-panel"><div className="cc-date">YOUR JOURNEY</div><h1>Five rounds</h1><p className="cc-muted">{completedRounds} of 5 rounds completed</p><ol className="cc-rounds">{rounds.map((round,i) => <li key={round} className={i + 1 === game.current_round ? "cc-current" : ""}><span className="cc-number">{i+1}</span><div><strong>{round}</strong><small>{i < completedRounds ? "Completed" : i + 1 === game.current_round ? "Up next" : "Locked"}</small></div><span className="cc-round-value">$6</span></li>)}</ol><button className="cc-primary" disabled={game.current_round === null} onClick={() => setScreen("gameplay")}>{game.current_round === null ? "Rounds completed" : `Continue round ${game.current_round}`}</button><button className="cc-secondary" onClick={() => { setReviewRules(true); setScreen("rules"); }}>View rules</button></section>}
    {screen === "gameplay" && <Gameplay onBalance={onBalance} onRoadmap={() => window.location.reload()} />}
    {screen === "finale" && <Finale onBalance={onBalance} />}
    {saving && <p className="cc-muted" role="status">Saving progress…</p>}
    {navigationError && <p role="alert">{navigationError}</p>}
  </main>;
}
