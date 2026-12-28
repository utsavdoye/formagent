/** @type {import('next').NextConfig} */

// Security headers for every page.
//
// The Content-Security-Policy is a list of the only places this site is
// allowed to load things from. If someone ever manages to slip HTML into a
// page (a form title, an answer), the browser still refuses to load a script
// from their server, send data to their server, or show our pages inside
// their site to trick a click. Everything the site really uses is listed:
// itself, Supabase, Google Fonts, and Google profile pictures.
//
// 'unsafe-inline' for scripts is needed because Next.js writes small inline
// scripts into every page to start React. Removing it would mean a per-request
// nonce on every page; the other rules still do most of the work.

const supabase = (() => {
  try {
    return new URL(process.env.NEXT_PUBLIC_SUPABASE_URL || "").origin;
  } catch {
    return "https://*.supabase.co";
  }
})();
const supabaseWs = supabase.replace(/^https:/, "wss:");
const dev = process.env.NODE_ENV !== "production";

function csp({ embeddable }) {
  return [
    "default-src 'self'",
    `script-src 'self' 'unsafe-inline'${dev ? " 'unsafe-eval'" : ""}`,
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' data: https://fonts.gstatic.com",
    `img-src 'self' data: blob: ${supabase} https://*.googleusercontent.com`,
    `connect-src 'self' ${supabase} ${supabaseWs}`,
    "media-src 'self' blob:",
    "worker-src 'self' blob:",
    "frame-src 'none'",
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    // A teacher may want to put a form inside Google Sites or a class page,
    // so the fill-in pages can be framed by any https site. Nothing else can.
    embeddable ? "frame-ancestors 'self' https:" : "frame-ancestors 'none'",
    ...(dev ? [] : ["upgrade-insecure-requests"]),
  ].join("; ");
}

const common = [
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  { key: "Permissions-Policy", value: "camera=(), geolocation=(), payment=(), usb=(), microphone=(self)" },
  { key: "Strict-Transport-Security", value: "max-age=63072000; includeSubDomains" },
  { key: "Cross-Origin-Opener-Policy", value: "same-origin" },
];

const nextConfig = {
  eslint: { ignoreDuringBuilds: true },
  // Don't announce the framework and version to anyone looking for targets.
  poweredByHeader: false,

  async headers() {
    return [
      {
        // Everything except the public fill-in pages.
        source: "/((?!f/).*)",
        headers: [
          ...common,
          { key: "X-Frame-Options", value: "DENY" },
          { key: "Content-Security-Policy", value: csp({ embeddable: false }) },
        ],
      },
      {
        source: "/f/:path*",
        headers: [
          ...common,
          { key: "Content-Security-Policy", value: csp({ embeddable: true }) },
        ],
      },
    ];
  },
};

export default nextConfig;
