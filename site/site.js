// "Support the developer": the address of a donation page (https://…). Empty: nothing about it is shown.
// The app has the same address in App/MCP/AgentConfig.swift (donate).
const DONATE = "";

if (DONATE.startsWith("https://")) {
  for (const link of document.querySelectorAll("a[data-donate]")) link.href = DONATE;
  for (const part of document.querySelectorAll("[data-support]")) part.hidden = false;
}
