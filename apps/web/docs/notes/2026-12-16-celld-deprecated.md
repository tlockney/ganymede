## 2026-12-16, celld deprecated in the agent's TypeScript notebooks skill (#1462)

cdp-kernel deprecates its celld target (tlockney/cdp-kernel#583, merged in
tlockney/cdp-kernel#585): celld
has been archived upstream, and workerd covers what it did. The built-in
agent's typescript-notebooks skill now says `cdp-celld` is deprecated and
points to `cdp-workerd`, so the agent doesn't suggest it as an equal
choice.
