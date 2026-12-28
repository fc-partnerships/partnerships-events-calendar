# Diagrams

Figures 1 to 10 (Section II, Data Flow Diagrams), Figure 11 (Section IV, use case diagram), Figure 12 (Section V, entity relationship diagram) and Figure 13 (Section VI, deployment diagram) of the Partnerships Events Calendar system documentation.

Each figure has its Mermaid source (`.mmd`) and a rendered image (`.png`). To re-render one after editing it:

```bash
npx -p @mermaid-js/mermaid-cli mmdc -i fig02-logical-level0.mmd -o fig02-logical-level0.png -s 2 -b white
```

CR-08 (Slack posts) is on hold, so the documentation shows Figures 1, 2, 7, 8 and 11 without Slack. Those versions end in `-no-cr08`. The files without that ending include CR-08 and replace them when it resumes. Figures 2, 5, 8 and 11 include CR-09 (direct team assignment). Figures 1, 2, 7, 8 and 12 include CR-10 (Monday email to admins).

All diagrams use the ELK layout (`%%{init: {"layout": "elk"}}%%`), which mermaid.live also supports.
