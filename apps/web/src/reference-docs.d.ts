declare module 'virtual:reference-docs' {
  export interface BundledReferencePage {
    readonly id: string;
    readonly label: string;
    readonly title: string;
    readonly packageName: string;
    readonly packageVersion: string;
    readonly markdown: string;
  }

  /** Bundled cell API reference pages available in this build (scripts/reference-docs.ts, #423). */
  const pages: readonly BundledReferencePage[];
  export default pages;
}
