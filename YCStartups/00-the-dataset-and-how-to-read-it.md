# 00 — The dataset, and how to read it

This collection is an analysis of every Y Combinator batch from Winter 2023 through
Fall 2026, read directly out of YC's own startup directory on **18 December 2026**.
Before any of the conclusions in the later files are worth anything, you need to know
exactly what was counted, what was sampled, and where the numbers can mislead you.
That is what this file is for.

## Why start in 2023

The cut-off is not arbitrary. ChatGPT was released at the end of November 2022. The
Winter 2023 batch is the first cohort whose *applications* were written before that
release but whose *demo day* happened after it, and the first whose founders could
assume a capable general-purpose language model existed as a building block. Every
batch after that is, in some sense, a reaction to it.

So "since 2023" is really "the post-ChatGPT era of YC," and four years is now long
enough that you can watch a whole idea cycle play out: the wrapper era, the agent era,
the agent-infrastructure era, and the physical-AI era. File 01 walks that arc.

## What the directory actually contains

YC's directory (`ycombinator.com/companies`) is a faceted search over every company
the fund has ever backed — 6,422 entries on the day it was read. Each entry carries:

- a one-line description, written by the company and **kept current**, not frozen at
  demo day;
- a batch label (Winter 2023, Summer 2023, …);
- exactly one top-level industry (B2B, Fintech, Consumer, Industrials, Healthcare,
  Education, Real Estate and Construction, Government);
- usually one sub-industry tag (Infrastructure, Security, Defense, Payments, …);
- an HQ location, or "Remote".

Two of those properties matter enormously for interpretation.

**The descriptions are current, not historical.** When you read that Morph (Summer
2023) builds "fast models optimized for coding agents," that is what Morph does *now*.
In mid-2023, coding agents in the modern sense barely existed. The directory therefore
shows you where each cohort *ended up*, not what it pitched. That is actually more
useful for the question "what is being built," but it means you cannot use the
directory to date an idea's first appearance. For that you need demo-day coverage.

**Industry is single-valued, sub-industry is not always present.** A company that
builds robot control software is tagged Industrials, not B2B, even though it sells
software to businesses. A company selling AI underwriting to insurers is Fintech, not
B2B. This is why the raw B2B share understates how much of YC is software: a large
part of Industrials and Healthcare is software too. Keep that in mind every time you
see a sector percentage.

## The headline counts

These are facet counts read straight from the directory, with all batches in a given
year selected together. They are exact, not estimates.

| Year (batches) | Total | B2B | Industrials | Healthcare | Fintech | Consumer | RE & Construction | Education |
|---|---|---|---|---|---|---|---|---|
| 2023 (W23, S23) | 493 | 334 | 12 | 51 | 48 | 31 | 10 | 6 |
| 2024 (W24, S24, F24) | 589 | 372 | 41 | 62 | 38 | 54 | 11 | 5 |
| 2025 (W25, X25, S25, F25) | 623 | 400 | 63 | 48 | 36 | 43 | 13 | 11 |
| 2026 (W26, X26, S26, F26) | 854 | 483 | 167 | 70 | 68 | 44 | 15 | 1 |
| **2023–2026 total** | **2,559** | **1,589** | **283** | **231** | **190** | **172** | **49** | **23** |

The remaining ~22 companies sit in Government or are untagged.

As shares of each year's cohort:

| Year | B2B | Industrials | Healthcare | Fintech | Consumer |
|---|---|---|---|---|---|
| 2023 | 67.7% | 2.4% | 10.3% | 9.7% | 6.3% |
| 2024 | 63.2% | 7.0% | 10.5% | 6.5% | 9.2% |
| 2025 | 64.2% | 10.1% | 7.7% | 5.8% | 6.9% |
| 2026 | 56.6% | 19.6% | 8.2% | 8.0% | 5.2% |

Two movements dominate, and everything in file 01 follows from them:

1. **Industrials goes from a rounding error to a fifth of the batch.** 12 companies in
   2023, 167 in 2026 — a 14× increase in absolute terms while the cohort itself grew
   only 1.7×. Nothing else in the dataset moves like this.
2. **B2B's share falls by eleven points (67.7% → 56.6%), but its absolute count keeps rising** (334 →
   483). B2B is not shrinking; it is being diluted by a new category. Both things are
   true at once, and reporting only the percentage would be misleading.

Note also the cohort sizes themselves. YC ran two batches a year through 2023, three
in 2024, and four from 2025 onward. The per-year totals rise partly because YC
switched to a quarterly cadence, not only because batches got bigger. Fall 2026 (239)
is the largest single batch in the window; Winter 2027 (34 companies listed so far) is
still filling in and is excluded from all analysis here.

## Geography: a quiet but important shift

The HQ facets are overlapping (a company can be both "Remote" and counted in
America/Canada), so you cannot sum them. But the trend within each facet is clean:

| Year | America / Canada | Remote | Europe |
|---|---|---|---|
| 2023 | 369 of 493 (75%) | 239 (48%) | 48 (10%) |
| 2024 | 501 of 589 (85%) | 190 (32%) | 50 (8%) |
| 2025 | 528 of 623 (85%) | 104 (17%) | 64 (10%) |
| 2026 | 760 of 854 (89%) | 145 (17%) | 61 (7%) |

Remote-first collapsed from roughly half the 2023 cohort to a sixth. US concentration
rose to nearly nine in ten. Scrolling the 2026 listings, the HQ line is "San Francisco,
CA, USA" with a monotony that the 2023 listings — full of Berlin, Paris, Tel Aviv,
Bengaluru, Mexico City, London — simply do not have.

This matters for the skills question in file 04. A hiring market concentrated in one
city with an in-person norm behaves very differently from a distributed one.

## How the company-level sampling was done

Facet counts are exhaustive. The company-by-company reading is not. The directory
paginates at forty entries and loads more on scroll, so reading all 2,559 descriptions
was not practical. Instead:

- **Industrials:** 80 of 283 read (28%), weighted to 2026 where the growth is.
- **B2B:** roughly 220 of 1,589 read (14%), split deliberately across three windows —
  2023, 2024–2025, and 2026 — so the *change* in what B2B means is visible rather than
  only the current state.
- **Fintech, Healthcare, Consumer:** 40 each, newest-first.

Default sort is newest batch first, so every sample is recency-weighted. The 2023 B2B
sample is the exception — batches were filtered to W23 and S23 only, so it is a clean
look at that cohort.

### What this sampling can and cannot support

It supports **taxonomy** and **relative prominence**: if forty consecutive Fall 2026
B2B entries contain nine companies selling infrastructure for agents and one selling
a CRM, that is a real signal about what the batch is made of. It supports claims of
the form "this category exists and is large."

It does **not** support precise category percentages. "About a third of 2026 B2B is
agent infrastructure" is an honest reading of the sample; "34.2%" would be false
precision. Everywhere in files 01–03, category sizes are stated as ranges or as
rank order, never as decimals.

## On funding and "breakout" claims

You will notice that files 01–03 name a lot of companies and almost never name a
funding round. That is deliberate.

Third-party trackers that rank YC companies by money raised are easy to find and
unreliable. In checking them for this collection, one widely-cited analysis attributed
a company's round to a different company, credited another with a founder's
*previous* company's raise, and listed a well-known AI search company as a YC alum
when it has never been in a batch. The analysis's own author flagged some of these.

So the rule used here: **batch membership and company descriptions come from YC's
directory and are reliable; funding figures are not asserted unless they can be traced
to a primary source.** One funding-adjacent fact was verified directly against the
directory and is used in file 02 — Starcloud, the orbital-datacenter company, is
Summer 2024.

If you want funding data, go to Crunchbase or the companies' own announcements. Do not
take it from a listicle, and do not take it from this collection.

## The moat question, and why it needs a framework

The brief behind this collection asked for "a brief moat" for each sector. That phrasing
hides a trap, so file 02 answers it carefully rather than quickly.

A seed-stage company usually does not *have* a moat. It has a hypothesis about where a
moat might form if it survives. The useful question is not "what is this company's
moat" but "**what kind of moat is even available in this sector, and what has to go
right for the company to reach it?**" Two companies with identical products can have
completely different defensibility depending on whether their sector permits data
accumulation, regulatory lock-in, physical supply-chain control, or nothing at all.

File 02 therefore sets out seven moat types, says which are actually reachable in each
sector, and is explicit about where the honest answer is "none yet, and possibly never."

## How to read the rest of this collection

- **[01 — The four-year arc](01-the-four-year-arc-2023-to-2026.md)** — how the batches
  changed, and the mechanism behind each shift. Read this first; the sector file makes
  more sense once you understand the arc.
- **[02 — Sector by sector, with moats](02-sector-by-sector-and-their-moats.md)** — the
  seven moat types, then each sector: what is being built, by whom, and what
  defensibility is available.
- **[03 — The AI and software stack dissected](03-the-ai-software-stack-dissected.md)** —
  the deep cut on tech startups: twelve layers of what AI/software companies are
  actually building, with examples from the directory.
- **[04 — Skills for a senior software engineer](04-skills-for-a-senior-engineer.md)** —
  what this landscape implies you should learn, what is durable, what is already
  commoditized, and an honest ordering.
