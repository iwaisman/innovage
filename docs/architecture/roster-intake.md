# Roster intake: how it works

This document describes roster file intake **as it is implemented**
(October 2026): what each class and object does, how they call each other, and
what happens to a file from the moment a user clicks *Ingest* until the run
finishes.

A roster has two files, and each is ingested the same way by a shared
pipeline:

| File | What a row does | Row processing |
|---|---|---|
| **Provider** | Creates or updates a Provider (a person Account with the Provider record type) | `ProviderIntakeService` |
| **Relationships** | Creates or terminates a relationship between a Provider and a Healthcare Facility | `RelationshipIntakeService` |

History and decisions:
[docs/plans/provider-bulk-intake.md](../plans/provider-bulk-intake.md)
(provider),
[docs/plans/relationships-intake.md](../plans/relationships-intake.md)
(relationships). For why rows are processed one slice at a time rather than in
parallel, see
[docs/plans/parallel-chunk-processing.md](../plans/parallel-chunk-processing.md).

## 1. What it does

A `Roster_Intake__c` record belongs to an **Organization** and holds up to two
files, stored as Salesforce Files (ContentDocument). Intake reads every row
of one file and reports, for each row, what was done or why it could not be.

Each processing of a file is recorded as a **Run** (`Roster_Intake_Run__c`,
with File Type Provider or Relationships). Every error or warning found is
recorded as an **Issue** (`Roster_Intake_Issue__c`).

The work is done by a **Batch Apex** job (`RosterIntakeBatch`). Files are
limited to **5,000 rows**.

## 2. Batch Apex in brief

A batch class has three methods, and Salesforce calls them for us:

- **`start()`** runs once and returns the complete list of work items.
  Salesforce keeps that list.
- **`execute(scope)`** runs once per **slice** of that list (200 items here),
  each in its own transaction with fresh governor limits, one slice after
  another.
- **`finish()`** runs once, after the last slice.

If a slice throws, only that slice is rolled back. The job continues with the
next slice, and `finish()` still runs. There is no automatic retry.

Values set in `start()` reach `execute()` only if the class implements
`Database.Stateful`. We use it to carry the CSV header row, the file type's
row processor and the Run's context.

## 3. Components

### Shared pipeline

| Class | Responsibility |
|---|---|
| `RosterIntakeRunController` | `@AuraEnabled` entry points for the `rosterIntakeRunPanel` LWC: `getActiveRun(recordId, fileType)` (first fails any stuck Run, then returns the roster's Queued or Running Run of that type, or null), `startRun(recordId, fileType)` and `cancel`. Converts `RunException` into `AuraHandledException`. |
| `RosterIntakeRunService` | The user actions: start a Run of a file type (pin the file version, create the Run, launch the batch), cancel. Also holds the shared constants, `processorFor(fileType)`, `finish()` (set a Run's final status) and `failAbandonedRuns()`. |
| `RosterIntakeBatch` | The processing, for any file type. `start()` loads and parses the whole file and prepares the Run's context; `execute()` hands one slice of rows to the file type's processor and records Issues and counts; `finish()` sets the final status. |
| `RosterRowProcessor` | The interface each file type implements: `requiredHeaders()`, `knownHeaders()` (every column it reads; the others are reported as UNKNOWN_COLUMNS), `prepare(context)` (once per Run) and `ingestAll(rows, context)` (once per slice). |
| `RosterIntakeIssues` | The catalog of every Issue code: its severity (Error or Warning), the file type(s) that raise it, and when it is raised. Issues are raised with a catalog entry, never a bare code; `RosterIntakeRow.Result.fail()` and `RosterIntakeRow.Warning` reject an entry of the wrong severity, and `RosterIntakeBatch` writes each Issue's code and severity from its entry. New codes are declared here and added to the restricted `Roster_Intake_Issue__c.Code__c` picklist; `RosterIntakeIssuesTest` checks the two match. |
| `RosterIntakeRow` | The shared types: `Input` (row number and values), `Result` (outcome, error, warnings, values to copy onto Issues), `Warning` (the one warning type every file type uses, from where a warning is raised to the Issue), and `Context` (roster, Organization, run date, Organization scope). |
| `CsvParser` | RFC 4180 CSV parser. `parse()` returns every record; `toHeaders()` trims and validates the header row. |

### Provider file

| Class | Responsibility |
|---|---|
| `ProviderIntakeService` | Row logic. `ingestAll(rows)`: maps the rows, matches them against existing Providers, and performs the inserts and updates. `ingest(row)` is the single-row form. Its `Processor` adapts it to `RosterRowProcessor`. |
| `ProviderCsvMapping` | Maps CSV headers to Account fields (and, in `HEALTHCARE_PROVIDER_MAPPINGS`, HealthcareProvider fields). Validates and normalizes values (phone, email, dates, SSN, NPI, state, ZIP, picklists, and multi-select picklists split on `MULTI_PICKLIST_SEPARATOR`, currently `;`) and defines each field's update policy (OVERWRITE, FILL_IF_BLANK, INSERT_ONLY). `YES_NO_INVERTED` stores Yes as false and No as true. Invalid values are dropped as warnings. `NEW_PROVIDER_VALUES` holds fixed values every Provider created by intake gets (`Credentialing_Method__c` = Delegated); existing Providers are never changed by it. `parseDate` is shared with the relationships file. The full column list is in [docs/specs/provider-file-mapping.csv](../specs/provider-file-mapping.csv). |
| `ProviderSpecialtyService` | `apply(requests)`: after the Provider saves, links each Provider to the NUCC specialties in its row (Primary / Secondary Provider Specialty) through HealthcareProviderTaxonomy records. Three queries and at most one update and one insert per slice. |
| `HealthcareProviderFieldService` | `apply(requests)`: after the Provider saves, writes the row's HealthcareProvider columns (`ProviderCsvMapping.HEALTHCARE_PROVIDER_MAPPINGS`) to the Provider's HealthcareProvider. Two queries and at most one update per slice. |
| `ProviderMatcher` | `matchAll(requests)`: finds the existing Provider for each row by Unique ID and/or NPI, with **one** query for all rows. Used by both file types. |
| `AccountMatchResult` | The outcome of matching one row: UNIQUE_MATCH, NO_MATCH, or an error outcome. |
| `InnovAgeUniqueId` | Parses and validates an InnovAge Unique ID (prefix + 9-digit auto-number + 3-character Id suffix; `P` for Providers, `MF` for facilities). |

### Relationships file

| Class | Responsibility |
|---|---|
| `RelationshipIntakeService` | Row logic (section 7). `ingestAll(rows, context)`: reads the rows, matches Providers and facilities, plans each row against a ledger of the slice's relationships, then saves with at most one update and one insert. `ingest(row, organizationId)` is the single-row form. Its `Processor` computes the Organization scope in `prepare`. |
| `RelationshipCsvMapping` | The column names, the Terminate value (blank / Single / All), and every column-to-field mapping: `RELATIONSHIP_MAPPINGS` (Limitations, Scheduling URL, Telemedicine, Include in Directory? → `Exclude_From_Directory__c`, inverted) and the explicit `START_DATE_MAPPING` (`InitialStartDate`), `TERMINATION_DATE_MAPPING` (`TerminationDate`) and `TERMINATION_NOTES_MAPPING` (`Termination_Notes__c`), whose write rules `RelationshipIntakeService` applies itself. |
| `OrganizationScope` | `forOrganization(id)`: the Organization and every Organization below it (`Account.ParentId`), one query per level. |
| `FacilityMatcher` | `matchAll(requests, organizationId, scope)`: finds the facility for each row by Unique ID, NPI or address, and checks that it is in scope. At most two queries for all rows. |

### Data, UI and access

| Component | Responsibility |
|---|---|
| `Roster_Intake__c` (display fields) | Shown on the RosterIntake tab's list views and the record page header (compact layout). Provider Runs / Relationship Runs count the roster's Runs of each file type, and Last Provider Run / Last Relationship Run are the latest of their start times. All four are roll-up summaries that Salesforce keeps current, so no code is involved. Provider File Uploaded and Relationships File Uploaded are checkbox formulas. The files' names are not shown: the file fields hold a ContentDocument Id as text, which a formula cannot follow. |
| `Roster_Intake_Run__c` | One processing of one file version; a Master-Detail child of `Roster_Intake__c`. Holds the file type, status, the pinned file version, Rows Total, the outcome counters (Rows Inserted, Rows Updated, Rows Terminated, Rows Unchanged, Rows Errored, Rows With Warnings) and the batch job Id. The counters count **rows**. |
| `Roster_Intake_Issue__c` | One error or warning for one CSV row; a Master-Detail child of the Run. Links the Provider (both file types) and, for relationships, the facility, and keeps the row's key values. |
| `Roster_Intake_Run__c.Results__c` | A text formula that summarizes a Run's counts in one column, e.g. "5000 rows · 4966 new · 34 err · 44 warn". The abbreviations are new = inserted (Providers or relationships), upd = updated, term = rows that terminated relationships, same = unchanged, err = errors, warn = rows with warnings. Zero counts are left out. The rows part reads "1200 of 5000 rows" when not every row was processed. The individual count fields remain the source for sorting, filtering and reports. |
| `rosterIntakeRunPanel` (LWC) | The control panel for one file type, chosen by its App Builder property **File Type**. The roster page has two: "Provider Intake" and "Relationship Intake". It has an *Ingest …* button, which asks for confirmation and is disabled while a run of its type is active. While a run is Queued or Running, it shows that run with a progress bar, the counts so far and a *Cancel* button, and refreshes every 3 s. When the run ends, it fires a standard page refresh so the run appears in its runs list and the header counts update. |
| `Roster_Intake_Record_Page` | The RosterIntake record page: details, the `rosterIntakeFiles` panel, then for each file type its control panel and its runs list (**Provider Intake Runs**, **Relationship Intake Runs**). Each list is a standard Dynamic Related List of the roster's finished Runs of that type (Status Completed, Completed with Errors, Failed or Cancelled), newest first, showing Name, Status, Started At, Results, Failure Message, Created By and Version Number, with no action bar. Active runs appear only in the control panels. |
| `Roster_Intake_Run_Record_Page` | The Run record page (desktop): the Run's details and counters, then **Errors** and **Warnings** tabs. Each tab is a standard Dynamic Related List of the Run's Issues, filtered by Severity and sorted by Row Number, showing Severity, Row, Code, Column, Message, Provider and Facility. Standard components are preferred over custom ones here, which is why there is no custom Issues component. |
| `Roster_Intake` (permission set) | Grants Read on Runs and Issues and their fields, Read/Create/Edit on Roster Intake, visibility of its tab, and access to the controllers. |

## 4. How the classes relate

```mermaid
flowchart TD
    LWC["rosterIntakeRunPanel (LWC)"] -->|getActiveRun / startRun / cancel| CTRL[RosterIntakeRunController]
    CTRL --> RUN[RosterIntakeRunService]
    RUN -->|Database.executeBatch| BATCH[RosterIntakeBatch]
    BATCH -->|finish / constants / processorFor| RUN

    BATCH -->|"start(): parse"| CSV[CsvParser]
    BATCH -->|"prepare / ingestAll"| PROC{{RosterRowProcessor}}

    PROC -.->|Provider| PSVC[ProviderIntakeService]
    PSVC --> MAP[ProviderCsvMapping]
    PSVC --> PMATCH[ProviderMatcher]

    PROC -.->|Relationships| RSVC[RelationshipIntakeService]
    RSVC --> RMAP[RelationshipCsvMapping]
    RSVC --> PMATCH
    RSVC --> FMATCH[FacilityMatcher]
    RSVC --> SCOPE[OrganizationScope]

    PMATCH --> UID[InnovAgeUniqueId]
    FMATCH --> UID

    RUN -.->|creates| RUNOBJ[(Roster_Intake_Run__c)]
    BATCH -.->|updates| RUNOBJ
    BATCH -.->|inserts| ISSUE[(Roster_Intake_Issue__c)]
    BATCH -.->|reads pinned version| CV[(ContentVersion)]
    PSVC -.->|insert / update| ACC[(Account: Provider)]
    RSVC -.->|insert / update| HPF[(HealthcarePractitionerFacility)]
```

The layers have clear boundaries:

- **`RosterIntakeRunService`** handles what users do with Runs.
- **`RosterIntakeBatch`** handles files and slices: it turns CSV records
  into `RosterIntakeRow.Input`s, and `Result`s into Issues and counters. It
  knows nothing about any file type's rows.
- **Row logic** (each file type's service and below) knows only rows and
  results. It knows nothing about Runs, files or slices.

## 5. Lifecycle of a Run

### 5.1 Starting (synchronous, in the user's request)

`RosterIntakeRunService.startRun(rosterIntakeId, fileType)`:

1. Checks that the user can **edit** the roster (`UserRecordAccess`), then
   locks the roster row (`FOR UPDATE`) for the rest of this transaction.
2. Finds the file type's file's **latest version** and rejects files over
   3 MB. This is a quick guard; the real limit is 5,000 rows, checked in
   `start()`.
3. Fails any active Run whose batch job has already ended (see section 8), then
   refuses to start if the roster still has a Queued or Running Run **of any
   file type**. Different rosters run independently.
   - The lock in step 1 makes this check safe against two simultaneous clicks.
   - The check itself is what stops a second Run while one is processing,
     which takes minutes.
4. Inserts the Run with status **Queued** and the file type, pinning the
   ContentVersion Id, version number and checksum.
5. Launches `RosterIntakeBatch` with `Database.executeBatch(..., 200)` and
   stores the job Id on the Run.

### 5.2 Processing (asynchronous, Batch Apex)

```mermaid
sequenceDiagram
    participant SF as Salesforce batch engine
    participant B as RosterIntakeBatch
    participant P as File type's RosterRowProcessor

    SF->>B: start()
    B->>B: load pinned file, check encoding,<br/>headers and row count, parse all rows
    B->>P: prepare(context)
    B-->>SF: list of rows (row number + values)
    loop each slice of 200 rows, one at a time
        SF->>B: execute(slice)
        B->>P: ingestAll(rows, context)
        P-->>B: one Result per row
        B->>B: insert Issues, add counts to the Run
    end
    SF->>B: finish()
    B->>B: set Completed / Completed with Errors / Failed
```

**`start()`** (once):

1. Locks the Run. If it is no longer Queued (it was cancelled), returns an
   empty list. Otherwise it sets the status to **Running**.
2. Picks the processor for the Run's file type.
3. Loads the pinned file version as text and parses all of it.
4. Checks that the file isn't empty and has the processor's required columns,
   and that it has at most 5,000 data rows. When a required column is missing,
   the failure message also names the columns the processor does not know
   (`knownHeaders()`), since one is often the missing column misspelt.
5. Builds the Run's context (roster, its Organization, the run date) and lets
   the processor add to it (`prepare`). The relationships processor computes
   the Organization scope here, once for the whole Run.
6. Stores the header, processor and context on the batch object
   (`Database.Stateful`) and Rows Total on the Run.
7. If the header has columns the processor does not know (compared exactly,
   case and spacing included), inserts one **UNKNOWN_COLUMNS** warning on
   row 1 (the header) that names them all, in file order. It is the only Issue
   not about a data row, so it does not count toward Rows With Warnings.
   `ProviderCsvMapping.knownHeaders()` and `RelationshipCsvMapping.knownHeaders()`
   are built from the same constants and mapping lists that `mapRow` reads.
8. Returns one `RowItem` per data row: its spreadsheet row number and its values
   as a list. The header names are stored once rather than in every row.

Any file-level problem marks the Run **Failed** and returns an empty list, so no
slice runs.

**`execute(slice)`** (once per 200 rows):

1. Locks the Run. If it is no longer Running (it was cancelled), does nothing.
2. Turns each row into a header → value map. A row with the wrong number of
   columns becomes a COLUMN_COUNT Issue instead.
3. Calls the processor's `ingestAll(rows, context)`.
4. Turns each result into counter increments (Rows Processed, then Rows Inserted,
   Rows Updated, Rows Terminated, Rows Unchanged or Rows Errored, and Rows With Warnings) and
   Issues: one Error Issue per error, and one Warning Issue per warning. Each
   Issue gets the row's key values (Provider, facility, keys as supplied).
5. Inserts the Issues and saves the counters.

All of a slice's work commits together, or not at all.

**`finish()`** (once):

- If the Run is no longer Running (it failed in `start()` or was cancelled),
  does nothing.
- If Rows Processed is less than Rows Total, some slice failed. The Run becomes
  **Completed with Errors**, or **Failed** if no row was processed. The failure
  message gives the number of missing rows and the job's error.
- Otherwise the Run becomes **Completed**, or **Completed with Errors** if any
  row errored.

### 5.3 Status transitions

```mermaid
stateDiagram-v2
    [*] --> Queued: startRun
    Queued --> Running: start() begins
    Queued --> Cancelled: cancel
    Running --> Completed: finish(), all rows processed, none errored
    Running --> CompletedWithErrors: finish(), errored rows or a failed slice
    Running --> Failed: file-level problem in start(),<br/>every slice failed, or job ended abnormally
    Running --> Cancelled: cancel
```

## 6. Provider file: inside a slice (`ProviderIntakeService.ingestAll`)

Required columns: Provider Unique ID, Individual NPI, Last Name.

For a list of rows it:

1. **Maps** each row with `ProviderCsvMapping.mapRow`. This yields the key
   values (Unique ID and NPI), the valid normalized field values, and a warning
   for every dropped value. Warnings never contain the value itself.
2. **Matches** all rows at once with `ProviderMatcher.matchAll`:
   - Rows with no key, or a malformed key, get an error result immediately.
   - The other rows' keys are combined into **one** query.
   - Each row is then evaluated against the Providers its keys identify:
     - A supplied Unique ID must exist (otherwise UNKNOWN_UNIQUE_ID).
     - If the two keys identify different Providers, the result is
       MULTIPLE_MATCHES.
     - If the matched Provider's stored NPI differs from the row's NPI, the
       result is KEY_MISMATCH.
     - Otherwise the result is UNIQUE_MATCH, or NO_MATCH when no Provider is
       found.
3. **Plans** each row:
   - UNIQUE_MATCH: an update of the fields that changed. Each field's update
     policy is respected, and blank or invalid values are never written. A row
     with nothing to change is UNCHANGED. Addresses are written as a group
     (section 6.3).
   - NO_MATCH: an insert. A valid Last Name is required.
   - Any other outcome: an error.
4. **Saves** with at most one partial-success `Database.insert` and one
   `Database.update`, in system mode. Each save result is mapped back to the row
   that produced it; a failed save becomes a SAVE_ERROR on that row.
5. **Writes HealthcareProvider fields** with `HealthcareProviderFieldService`
   (section 6.2) for every row whose Provider was saved.
6. **Links specialties** with `ProviderSpecialtyService` (section 6.1) for every
   row whose Provider was saved.

### 6.1 Specialties

The Primary and Secondary Provider Specialty columns link a Provider to records
of Verifiable's NUCC taxonomy (`verifiable__VfiNUCCTaxonomy__c`). A link is a
`HealthcareProviderTaxonomy` (HPT) between the Provider's HealthcareProvider and
the taxonomy record (`NUCC_Taxonomy__c`, a lookup by record Id). The code is
also stored in `Taxonomy_Code__c`.

- **Reading:** a value is `<label>:<code>`. The code is the text after the
  last `:` (`ProviderCsvMapping.SPECIALTY_CODE_SEPARATOR`). This format is
  assumed until real files arrive.
- **Primary:** links the specialty and marks it primary. A different previous
  primary stays linked, unmarked; an existing secondary link is promoted rather
  than duplicated.
- **Secondary:** adds the link if missing. It never changes the primary flag.
- **Never removed:** a specialty missing from a later file stays linked.
- **New links:** `Name` = the taxonomy's name, `IsActive = true` (it defaults to
  false), `AccountId` left blank. The taxonomy's `Name` is assumed to be set by
  the NUCC taxonomy bulk load and its updates (stage and production); nothing
  in the org fills it in on insert, so a taxonomy record without one would give
  links named after its record Id.
- **Codes that can't be used:** an unknown code, or one shared by several
  taxonomy records (the code is not unique in the schema), is ignored with a
  warning (UNKNOWN_SPECIALTY / AMBIGUOUS_SPECIALTY). A link that fails to save
  is a warning (SPECIALTY_NOT_SAVED). The Provider is saved either way.
- **Outcome:** a specialty change makes an otherwise unchanged existing
  Provider UPDATED.
- **Existing links are found by `Taxonomy_Code__c`, not by the lookup.** The
  lookup is cleared (SetNull) if its taxonomy record is deleted, e.g. by a
  delete-and-reload of the taxonomy. Finding links by code means the next
  intake of that Provider refills the lookup instead of adding a second
  link. Reloading the taxonomy by upsert on `verifiable__Vuid__c` avoids this
  entirely.
- **Rows in one slice** are applied in order against one map of links, so no
  link is created twice; the last row's primary wins.

Verifiable also has its own Provider specialty object,
`verifiable__VfiProviderSpecialty__c`, which intake does not use.

### 6.2 HealthcareProvider fields

Columns in `ProviderCsvMapping.HEALTHCARE_PROVIDER_MAPPINGS` are fields of the
Provider's `HealthcareProvider` (found through `Account.Healthcare_Provider__c`),
not of the Account. Today that is one column: Provider Attests to Providing
Gender Affirming Care? → `Offers_Offered_Gender_Affirming_Services__c` (a Yes /
No picklist, OVERWRITE).

- They are mapped and validated like Account columns, into
  `MappedRow.healthcareProviderValuesByField`.
- After the Provider saves, `HealthcareProviderFieldService.apply` writes them:
  two queries and at most one update per slice, in system mode. Update policies
  apply as for Account fields (`ProviderCsvMapping.mayWrite`).
- **Rows in one slice** are applied in order: each row is compared with the
  value left by the rows before it, and the last row wins.
- **Outcome:** a change makes an otherwise unchanged existing Provider UPDATED;
  it is reported in `changesByField` as `HealthcareProvider.<field>`.
- **No HealthcareProvider, or a failed save:** warning
  HEALTHCARE_PROVIDER_NOT_SAVED. The Provider is saved either way.

### 6.3 Addresses

The mailing and billing addresses are each a `ProviderCsvMapping.AddressGroup`:
street (Line 1 and Line 2 joined with a line break), city, state and ZIP. The
parts share one update policy (currently OVERWRITE).

- **Insert:** each valid part is written, like any other field.
- **Update:** `ProviderIntakeService.rejectAddresses` checks each address the
  row gives (an address whose columns are all blank is left alone). If
  `AddressGroup.problems` finds anything, none of the address's parts are
  written; their per-column INVALID_VALUE warnings are replaced by one
  ADDRESS_NOT_UPDATED warning that lists every problem, with the problem
  columns in the Issue's Column. A part is a problem when its value is
  invalid, when it is blank in the row but not on the Provider, or when Line 2
  is given without Line 1. Line 2 may be blank when Line 1 is given.
- Otherwise the parts that differ are written. Comparison is exact (case and
  spaces count), by stakeholder decision.
- The rest of the row is unaffected: a rejected address does not stop other
  fields from being updated.

### Duplicate rows

Rows are not checked against each other; the stakeholder accepts duplicates.
What happens depends on whether the duplicate rows land in the same slice:

| Where the rows land | Result |
|---|---|
| Different slices | The first row inserts the Provider; later rows update it (or find it unchanged). |
| Same slice, new Provider | All are planned as inserts; the database rejects all but the first because `NPI__c` is unique (SAVE_ERROR). |
| Same slice, existing Provider | The rows' changes are merged into one update, because Salesforce rejects a DML list holding the same Id twice. Each row reports its own changes; the last row wins a field that several rows change. |

### Known risk: two Providers with the same CAQH ID

CAQH IDs are **not checked for duplicates**. This risk was accepted on
2026-10-20, on the understanding that CAQH IDs are unique in real roster files.
If two Providers do end up sharing one, the failure is delayed and confusing:

1. Both Providers are created normally. The CAQH ID is insert-only, and nothing
   checks it on insert.
2. The org flow **"Sync Individual Provider to Healthcare Provider"** runs on
   every **update** of a Provider Account. It copies `CAQH_ID__pc` to the
   Provider's `HealthcareProvider.CaqhIdentifier`, which is a **unique** field.
   The first Provider's next update therefore stores the ID there.
3. From then on, **every update of the second Provider fails**, even one that
   has nothing to do with CAQH. For example, a later roster file that only
   changes its phone number gets a SAVE_ERROR whose message is about another
   record:

   > We can't save this record because the "Sync Individual Provider to
   > Healthcare Provider" process failed. … DUPLICATE_VALUE: duplicate value
   > found: CaqhIdentifier duplicates value on record with id: 0cm…

   The same happens to manual edits in the UI.

**To fix the data:** correct or clear the CAQH ID on one of the two Provider
Accounts. The Id in the message is the *other* Provider's HealthcareProvider.
Details are in
[docs/issues/caqh-verifiable-flow-failure.md](../issues/caqh-verifiable-flow-failure.md).

## 7. Relationships file: inside a slice (`RelationshipIntakeService.ingestAll`)

A relationship is a `HealthcarePractitionerFacility` (HPF) linking a Provider's
`HealthcareProvider` (found through `Account.Healthcare_Provider__c`) to a
facility's `HealthcareFacility` (found through `Account.Healthcare_Facility__c`).
Its start and end dates are `EffectiveFrom` and `EffectiveTo` (decided
2026-12-14); `InitialStartDate` and `TerminationDate` are neither read nor
written. The service names them only through
`RelationshipCsvMapping.START_DATE_MAPPING` and `TERMINATION_DATE_MAPPING`.
The platform requires `EffectiveFrom` to be before `EffectiveTo`, so a
relationship cannot end on the day it starts.
For intake it is **active** when it has not ended: `EffectiveTo` is blank
or after the run date (decided 2026-11-06). This follows the org's `Active__c`
formula (kept in the repo:
`objects/HealthcarePractitionerFacility/fields/Active__c`; started, and not
past `EffectiveTo`) except that an HPF starting
in the future counts as active (so it is not duplicated and can be terminated),
and one whose `EffectiveTo` is the run date counts as ended (so a same-day
re-run neither terminates it again nor treats it as existing). `IsActive` is
neither read nor written.
HealthcareFacility is assumed to be one-to-one with its facility Account, so
the pointer is the only link considered.

Required columns (values may be blank): Provider Unique ID, Individual NPI,
Facility Unique ID, Facility NPI, Facility Shipping Address, Relationship Start
Date, Terminate.

### 7.1 Organization scope

A roster speaks for its **Organization and every Organization below it**
(children through `Account.ParentId`, their children, and so on; never its
parents). A facility is **in scope** when its HealthcareFacility's
`Legal_Owner__c` is one of these Organizations. Only relationships at in-scope
facilities are ever changed.

The scope is computed once per Run, in `start()` (`prepare`), one query per
level of the hierarchy, and carried to every slice in the context.

### 7.2 Steps

For a list of rows it:

1. **Reads** each row with `RelationshipCsvMapping.mapRow`. A Terminate value
   other than blank, Single or All is an error (INVALID_TERMINATE_VALUE). On a
   create row, a malformed start date is an error too (INVALID_START_DATE), so
   the user can correct it. Terminate rows ignore the start date, with a
   START_DATE_IGNORED warning if one is given. Termination Date and Termination
   Notes are for terminate rows only: on a create row they are an error
   (TERMINATION_COLUMNS_ON_CREATE_ROW); a malformed Termination Date is an error
   (INVALID_TERMINATION_DATE). A Terminate All row with facility
   columns filled in gets a FACILITY_COLUMNS_IGNORED warning.
2. **Matches Providers** with `ProviderMatcher.matchAll`, as for the provider
   file, except that NO_MATCH is an error (UNKNOWN_PROVIDER: this file never
   creates Providers) and the Provider must have a HealthcareProvider
   (PROVIDER_NOT_SET_UP).
3. **Matches facilities** (create and Terminate Single rows) with
   `FacilityMatcher.matchAll`:
   1. A **Facility Unique ID** must identify a facility
      (UNKNOWN_FACILITY_UNIQUE_ID). A given NPI or address that differs from
      the facility's non-blank one is FACILITY_KEY_MISMATCH. The address rule
      is deliberately strict for now and marked REVISIT in the code.
   2. Otherwise a **Facility NPI** (`Account.Group_Type_2_NPI__c`, not unique)
      must identify exactly one facility in scope: none is FACILITY_NOT_FOUND,
      several is MULTIPLE_FACILITY_MATCHES. A given address must agree.
   3. Otherwise the **address** (first line of `ShippingStreet`, compared
      ignoring case, extra whitespace and trailing punctuation) must identify
      exactly one facility in scope.
   4. No facility key at all is NO_FACILITY_KEY_VALUES.

   Then the facility must be in scope. Otherwise the error is
   FACILITY_NOT_IN_ORGANIZATION, and the message names the facility's Legal
   Owner (or says it has none) and the roster's Organization.
4. **Queries** the active HPFs of the slice's Providers (one query).
   Terminated HPFs are never changed, so they are not loaded.
5. **Plans** each row in file order against a **ledger** of the slice's
   relationships, keyed by (HealthcareProvider, HealthcareFacility):

   | Terminate | Ledger state | Result | Outcome |
   |---|---|---|---|
   | blank | no active HPF | New HPF: Name "Provider @ Facility", both links, `EffectiveFrom` (the run date if the file's is blank, since `Active__c` needs one) and the relationship fields (`RelationshipCsvMapping.RELATIONSHIP_MAPPINGS`: Limitations, Scheduling URL, Telemedicine, Include in Directory?) from the file. Nothing else is set (not `AccountId`, `PractitionerId`, `Predecessor_Record__c`, `InitialStartDate`, `TerminationDate` or `EffectiveTo`). A Provider who returns to a facility gets a new HPF; the terminated one is left as it is | INSERTED |
   | blank | active HPF | The relationship fields that differ (compared exactly; blank values change nothing) are updated, as each mapping's update policy allows. The start date can only be changed before the HPF starts (`updateStartDate`): when the stored one is after the run date, a different file date replaces it, unless it would fall on or after the HPF's `EffectiveTo`. Otherwise (started, no stored date, or after the end) a different file date gets a START_DATE_DIFFERS warning | UPDATED / UNCHANGED |
   | Single | active HPF | `EffectiveTo` = the file's Termination Date, or the run date; `Termination_Notes__c` = the file's notes if given. A date on or before an HPF's start date is a TERMINATION_BEFORE_START error (so an HPF created by an earlier row of the slice, starting on the run date, cannot be terminated on the run date) (for All, checked for every HPF before ending any). An HPF ending after the run date stays active in the ledger | TERMINATED (UNCHANGED if it already had both) |
   | Single | none | Nothing; NO_ACTIVE_RELATIONSHIP warning | UNCHANGED |
   | All | — | Terminate every active HPF of the Provider at an in-scope facility; if none, NO_ACTIVE_RELATIONSHIP warning | TERMINATED / UNCHANGED |

   Several active HPFs for one pair should not exist. A row that touches them
   still proceeds (a terminate ends all of them; a create creates nothing), with
   a MULTIPLE_ACTIVE_RELATIONSHIPS warning so the data can be investigated.

   Terminate rows ignore the relationship field columns, with one
   RELATIONSHIP_COLUMNS_IGNORED warning naming those filled in.

6. **Saves** with at most one partial-success update (terminations and field updates) and then
   one insert, in system mode. A row whose record fails to save
   becomes a SAVE_ERROR.

Intake does not set `IsActive` (decided 2026-11-06), so new HPFs keep its
default (false) and terminations leave it as it is. The org's
`Provider_Plan_Participation_AutoCreate` and
`Provider_Plan_Participation_AutoEndDate` flows react to `IsActive` only, so
creating or terminating a relationship through intake no longer creates or ends
a Provider Plan Participation.

### 7.3 Rows that touch the same relationship

Nothing in the database makes a (Provider, facility) relationship unique, so
the ledger in step 5 is what prevents duplicates. It lives only inside one
`ingestAll` call:

| Where the rows land | Result |
|---|---|
| Different slices | Each slice queries the database, which already holds the earlier slices' work. |
| Same slice, two creates | The second sees the first's pending insert and is UNCHANGED. |
| Same slice, create then terminate | One HPF is inserted, already terminated. |
| Same slice, terminate then create | The old HPF is terminated and a new one is inserted. |

### 7.4 Still provisional

The open questions and provisional decisions are tracked in
[relationships-open-questions.md](../plans/relationships-open-questions.md).
The ones that affect behaviour most: the definition of "active", address
disagreement being an error (marked REVISIT in the code), and the
single-line address.

## 8. Failure handling

| What goes wrong | Where | Result |
|---|---|---|
| Invalid value in a provider field (bad phone, ZIP, …) | `ProviderCsvMapping` | The value is dropped and a **Warning** Issue (INVALID_VALUE) is recorded. The rest of the row is ingested. |
| Malformed relationship start date on a create row | `RelationshipIntakeService` | An **Error** Issue (INVALID_START_DATE); the row is not ingested. Terminate rows ignore the start date. |
| Row cannot be matched or saved | matchers / services | An **Error** Issue is recorded with a code (a match outcome, MISSING_LAST_NAME, a facility code, SAVE_ERROR, COLUMN_COUNT, …). Other rows are unaffected. |
| A Provider update fails with a SAVE_ERROR about "Sync Individual Provider to Healthcare Provider" and `DUPLICATE_VALUE … CaqhIdentifier`, although the row changes something unrelated (e.g. the phone) | The org's flow, during the update | Another Provider has the same CAQH ID (a known, accepted risk; see section 6). Correct the CAQH ID on one of the two Providers, then re-run. |
| File-level problem: not UTF-8, empty, malformed CSV, missing required column, more than 5,000 rows, file version deleted | `RosterIntakeBatch.start()` | The Run is **Failed** with the reason (for a missing column, also the columns not recognized). No rows are processed. |
| The header has columns the file type does not read (unmapped, or misspelt) | `RosterIntakeBatch.start()` | Their values are ignored. One **Warning** Issue (UNKNOWN_COLUMNS) on row 1 names them all; the rows are processed as usual. |
| A slice throws, including on a governor limit | Salesforce | That slice is rolled back and the job moves on. `finish()` reports the missing rows (Completed with Errors, or Failed if every slice failed). Re-running the file is safe: rows already ingested come out UNCHANGED. |
| The job dies where the batch can't record it (e.g. a governor limit in `start()`) | `RosterIntakeRunService.failAbandonedRuns` | The Run would stay Queued or Running. Whenever runs are listed, and before a new Run starts, any active Run whose batch job has ended (Completed, Failed or Aborted) is marked **Failed**, with the job's error. |
| User cancels | `RosterIntakeRunService.cancel` | The Run is marked **Cancelled** and the batch job is aborted. A slice already in progress still commits; later slices find the Run cancelled and do nothing. |

## 9. Access and security

- Starting and cancelling check that the user can edit the roster.
  After that, Runs and Issues are written in **system mode**.
- The matchers (`ProviderMatcher`, `FacilityMatcher`, `OrganizationScope`) are
  `without sharing` and query in system mode, and Provider and relationship DML
  runs in system mode. Intake must see and write every record regardless of
  who uploaded the file; otherwise it would create duplicates of records the
  uploader cannot see, or compute a scope that depends on the uploader.
- The batch job runs as the user who started the Run.
- Users need the `Roster_Intake` permission set to see Runs and
  Issues. The classes use API 67.0, which applies field-level security by
  default.
- Issue messages never contain Provider field values. Sensitive values such as
  SSN and date of birth never appear in them. Relationship messages name
  facilities and Organizations, which are not sensitive.

## 10. Limits and measurements

| Setting | Value | Where |
|---|---|---|
| Maximum rows per file | 5,000 | `RosterIntakeBatch.maxRows` |
| Maximum file size | 3 MB: a quick guard before the job starts; a 5,000-row provider file is about 1.7 MB | `RosterIntakeRunService.maxFileBytes` |
| Rows per slice | 200, both file types | `RosterIntakeRunService.BATCH_SIZE` |
| Encoding | UTF-8 only | `RosterIntakeBatch.loadFile` |
| Row numbers | Spreadsheet rows, with the header as row 1 | `RosterIntakeBatch.start` |
| Organization hierarchy depth | 10 levels below the roster's Organization | `OrganizationScope.maxDepth` |

Measured in the `innovage` sandbox (2026-10-15), with a 5,000-row provider
run:

- **Whole run:** 3½ minutes, in 25 slices.
- **`start()`** (load and parse 5,000 rows): 9.7 s from start to finish.
  Salesforce does not report CPU or heap for a batch `start()`. CPU is
  therefore at most 9.7 s of 60 s. Heap is estimated at about 5 MB of 12 MB:
  roughly 1.7 MB of text plus 3.1 MB of parsed rows.
- **Each slice:** 0.5–0.6 s of CPU per 200 rows.

Relationships runs have **not been measured yet**. Each created or terminated
HPF runs two flows, so their slices will cost more. If they come close to the
limits, the slice size can be made per file type.

## 11. Testing

- A test can run only **one** `execute()` of a real batch job. The tests in
  `RosterIntakeRunServiceTest` therefore drive the batch directly:
  `start(null)`, then `execute(null, slice)` for each slice, then
  `finish(null)`, which is what Salesforce does. This lets them use several
  slices and simulate a failed slice by skipping it.
- The batch queued by `startRun` runs at `Test.stopTest()`. When a test has
  already driven the Run to completion, that job finds the Run finished and
  does nothing.
- Tests run as a user with the `Roster_Intake` permission set
  (`ProviderTestDataFactory.createIntakeUser` and `System.runAs`), because
  API 67.0 enforces field-level security in test code too.
- `RelationshipTestDataFactory` builds Organizations, facilities and Providers.
  The org's automation needs setup data that tests must create:
  - `createOwnershipRoles()` creates the Health Cloud reciprocal roles
    ("Parent Organization", "Facility Owner"). The org's `AARService`
    (another team's code) fails inserts of a child Organization or a
    HealthcareFacility with a Legal Owner without them.
  - Facility Accounts need a `Type` (validation rule).
  - The factory creates the HealthcareProvider / HealthcareFacility only if
    automation has not.
- `scripts/generate_roster_csv.py` generates synthetic provider files. Use
  `--existing-ids` to include update rows.
- `scripts/apex/createRelationshipTestData.apex` creates sandbox test data for
  relationships: Organizations under Acme (the test rosters' Organization), an
  unrelated Beacon Health hierarchy, and 12 facilities with Legal Owners. Its
  header lists what each facility is for. It refuses to run twice.
