// Switches of the website. Everything they show is in the pages already, hidden.

// "Support the developer": the address of a donation page (https://…). Empty: nothing about it is shown.
// The app has the same address in App/MCP/AgentConfig.swift (donate).
const DONATE = "";

// The guide for a server in one's own Cloudflare account. Only true once worker/ is on main: its link points there.
const CLOUDFLARE = false;

if (DONATE.startsWith("https://")) {
  for (const link of document.querySelectorAll("a[data-donate]")) link.href = DONATE;
  for (const part of document.querySelectorAll("[data-support]")) part.hidden = false;
}
if (CLOUDFLARE) {
  for (const part of document.querySelectorAll("[data-cloudflare]")) part.hidden = false;
  for (const part of document.querySelectorAll("[data-later]")) part.hidden = true;
}
