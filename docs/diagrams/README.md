# Diagrams

Figures 1 to 3 (Section I, the as-is and to-be BPMN diagrams and the time savings), Figures 4 to 14 (Section II, Data Flow Diagrams), Figure 15 (Section IV, use case diagram), Figure 16 (Section V, entity relationship diagram) and Figure 17 (Section VI, deployment diagram) of the Partnerships Events Calendar system documentation.

Figures 1 to 3 have their source as `.svg`. In commits made before Figures 1 to 3 were added, the other files have numbers that are three lower (`fig01` is now `fig04`). Figure 14 was added for CR-12, so in commits made before that, the use case, entity relationship and deployment diagrams are `fig14`, `fig15` and `fig16`.

Figures 4 to 17 have their Mermaid source (`.mmd`) and a rendered image (`.png`). To re-render one after editing it:

```bash
npx -p @mermaid-js/mermaid-cli mmdc -i fig05-logical-level0.mmd -o fig05-logical-level0.png -s 2 -b white
```

CR-08 (Slack posts) is on hold, so the documentation shows Figures 4, 5, 10, 11 and 15 without Slack. Those versions end in `-no-cr08`. The files without that ending include CR-08 and replace them when it resumes. Figures 5, 8, 11 and 15 include CR-09 (direct team assignment). Figures 4, 5, 10, 11 and 16 include CR-10 (Monday email to admins). Figures 4, 5, 10, 11 and 14 to 17 include CR-12 (sync with Partnerships Ops), which is for approval and not built yet.

The Mermaid diagrams use the ELK layout (`%%{init: {"layout": "elk"}}%%`), which mermaid.live also supports.
