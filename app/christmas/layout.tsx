import type { Metadata } from "next";
import type { ReactNode } from "react";
import "./christmas.css";

export const metadata: Metadata = {
  title: { absolute: "The Christmas Challenge" },
  description: "A Christmas morning challenge.",
  robots: { index: false, follow: false },
  icons: {
    icon: "/christmas/icon.svg",
    shortcut: "/christmas/icon.svg",
    apple: "/christmas/icon.svg",
  },
  openGraph: {
    title: "The Christmas Challenge",
    description: "A Christmas morning challenge.",
  },
};

export default function ChristmasLayout({ children }: { children: ReactNode }) {
  return <div className="christmas-app">{children}</div>;
}
