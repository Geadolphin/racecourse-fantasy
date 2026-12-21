import type { Metadata } from "next";
import { Analytics } from "@vercel/analytics/next";
import { Lato } from "next/font/google";

import "./globals.css";

import SiteLayout from "../components/SiteLayout";

const lato = Lato({
  subsets: ["latin"],
  weight: ["400", "700", "900"],
  variable: "--font-lato",
});

export const metadata: Metadata = {
  title: {
    default: "Racecourse Fantasy",
    template: "%s | Racecourse Fantasy",
  },
  description:
    "Build your fantasy stable and compete throughout the Spring Carnival.",
  icons: {
    icon: "/icon.png",
    shortcut: "/icon.png",
    apple: "/icon.png",
  },
};

export default function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  return (
    <html lang="en">
      <body
        className={`${lato.variable} min-h-screen bg-slate-50 text-slate-950`}
      >
        <SiteLayout>{children}</SiteLayout>

        <Analytics />
      </body>
    </html>
  );
}
