"use client";

import type { ReactNode } from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import Navbar from "./Navbar";
import { SeasonProvider } from "./SeasonProvider";

export default function SiteLayout({ children }: { children: ReactNode }) {
  const pathname = usePathname();
  const isChristmas =
    pathname === "/christmas" ||
    pathname?.startsWith("/christmas/");

  if (isChristmas) return <>{children}</>;

  return (
    <>
      <SeasonProvider>
        <Navbar />
        {children}
      </SeasonProvider>
      <footer className="border-t border-slate-200 bg-white">
        <div className="mx-auto flex max-w-7xl flex-col items-center justify-between gap-4 px-6 py-8 text-sm text-slate-500 md:flex-row">
          <p>© 2026 Racecourse Fantasy. All rights reserved.</p>
          <div className="flex items-center gap-6">
            <Link href="/privacy" className="transition hover:text-teal-600">
              Privacy Policy
            </Link>
            <Link href="/terms" className="transition hover:text-teal-600">
              Terms &amp; Conditions
            </Link>
          </div>
        </div>
      </footer>
    </>
  );
}
