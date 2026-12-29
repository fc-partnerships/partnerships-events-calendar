# Partnerships Ops sync (CR-12)

This keeps the events in the web app and in the Claude artifact **Partnerships Ops** the same, in both directions.

An Apps Script cannot open a Claude artifact. So two parts work together, with a private Google Sheet in between:

| Part | When | What it does |
| --- | --- | --- |
| This script | Every 5 minutes | Compares both sides, saves simple changes in the web app, and lists the updates for Ops on the **To Ops** tab |
| A scheduled Claude task (`claude-task.md`) | Weekdays at 8:20 AM, 12:20 PM and 4:20 PM, Manila time | Makes those updates in Ops, writes the results, and copies the Ops events to the Sheet |

So a change can take until the next Claude run to reach the other side.

## The rules

- **What goes to Ops:** every event with an assigned team or with Partnerships attending. Test events and past events do not.
- **What stays the same on both sides:** name, dates, region, type, status, team and assign-by date.
- **If both sides changed the same detail, the web app wins.** The replaced value is kept in the change history.
- **An admin decides on the Approvals page** about: a new team or status from Ops, a region that is not exact (Visayas), a date in the
  past, an event that seems to be the same as one of ours, an event that is gone from Ops, and any new name, date or region when
  account managers are already invited.
- **New Go events in Ops** are listed on **New finds**. An admin publishes or dismisses them.
- **The text in round brackets in an Ops event name stays in Ops.** It can hold amounts and notes. The same goes for team text that is not
  a team name.
- The sync never deletes an event, never assigns or drops a team, and never sends an email. In Ops it never changes attended,
  attended_by, shoutout or report_id.
- Each change made in Ops is logged in the artifact's own change log by "Web app sync". The daily Full Sync copies that log into the
  Partnerships Ops guide document, so nobody has to edit the guide by hand.

## Set up (about 20 minutes, once)

1. **Database.** In the Supabase SQL Editor, run `supabase/migrations/20261229000019_ops_sync.sql`. All four rows of the result should
   say `true`.
2. **Token.** Run this **once** and copy the result. Don't paste it in chat, email or the repository.
   ```sql
   select public.new_ops_token();
   ```
3. **Script.** Go to https://script.google.com, click **New project** and name it `Partnerships Ops sync`.
   - In **Project Settings**, tick **Show "appsscript.json" manifest file in editor**.
   - Replace `appsscript.json` and `Code.gs` with the files in this folder. Save.
   - In **Project Settings → Script Properties**, add `OPS_TOKEN` with the token from step 2.
4. **Sheet.** Pick `setUp` and click **Run**. Allow the access Google asks for. The log shows the link of a new private Sheet. Share it only
   with the other admin, by name. The sync stops if the Sheet is open to the company or to anyone with the link.
5. **Claude task.** Create the scheduled task as `claude-task.md` says, with the Google Sheets connector. Run it once by hand. This first run
   copies Ops to the Sheet, and adds one entry about the sync to the change log of Ops.
6. **Look first.** Pick `preview` and click **Run**. The log lists everything the sync would do. Nothing is changed.
7. **Switch on.** When the list looks right, pick `turnOn` and click **Run**.

## Day to day

| To | Do |
| --- | --- |
| Answer changes from Ops | Open **Approvals** in the web app. The time of the last sync is there too. |
| See if it is on, and what is waiting | Run `checkStatus`. |
| Send updates to Ops right away | Wait 5 minutes after the change, then run the Claude task by hand. |
| Stop the sync | Run `turnOff`, and switch the Claude task off. Updates that were not sent yet are taken back. |
| Start again | Switch the Claude task on, run it once, then run `turnOn`. Changes made in the meantime are compared then. |
| Change the token | Run the SQL in step 2 again and update `OPS_TOKEN`. The old token stops working. |

If a Claude run fails or stops halfway, nothing is lost: the next run goes on where it stopped. The Approvals page shows a warning when the
last run had a problem, or when there was no run for three days.

The Sheet belongs to the script. Don't edit its rows by hand.
