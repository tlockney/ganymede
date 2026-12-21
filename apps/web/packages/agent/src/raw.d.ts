// Markdown skills are imported as text by Vite's `?raw` query (#1149).
declare module '*.md?raw' {
  const text: string;
  export default text;
}
