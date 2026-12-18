# PDF And Web Crosswalk

## Canonical PDF

- Local repo path (when cached): `KeiOS/docs/小米超级岛模板库20260129.pdf`
- Direct link: `https://mag-admin.cnbj1.mi-fds.com/mag-admin/island/小米超级岛模板库20260129.pdf`
- Metadata from local file:
  - title: `小米超级岛模板库20260129`
  - created: `2026-01-29 10:15:41 +08`
  - pages: `112`

## Page map

### Expanded-state overview

- pages `2-23`: expanded template overview pages
- pages `24-50`: expanded appendix and JSON-oriented detail

High-signal anchors:
- page `2`: expanded-state template section starts
- page `15-23`: OS3-only tail templates including the `14-1 / 14-2 / 15 ... 21` range
- page `47-50`: action and intent related appendix details

### Summary-state overview

- page `72`: summary-state section starts
- pages `76-92`: summary templates `1-9`
- page `93`: small-island fallback rule
- page `94`: small-island templates `1-3`
- pages `95-112`: summary and small-island component JSON details

High-signal anchors:
- page `76`: template 1
- page `77`: template 2
- pages `80-81`: template 3
- page `82`: template 4
- page `84`: template 5
- page `86`: template 6
- pages `89-90`: template 7
- page `91`: template 8
- page `92`: template 9
- page `94`: small-island 1-3
- page `112`: small-island icon-text note again confirms `imageTextInfoRight(type = 6)`

## Numbering drift rule

Use this rule when PDF and Web numbering differ:

1. Trust Web for current public numbering and latest supported surface.
2. Trust PDF for page-structured examples, appendix grouping, and screenshot layout.
3. Preserve both numbers in local docs or code when the family is clearly the same.

Current known drift:

- PDF tail shows `14-1 / 14-2 / 15 ... 21`
- Web `pId=2142` includes `模版22`
- KeiOS local catalog keeps both `TEMPLATE_21` and `TEMPLATE_22` to reflect this drift explicitly

## When to open the PDF

Open the PDF when you need:

- exact example layout
- page-scoped template browsing
- appendix limits such as text overflow, image sizing, or progress drawing
- confirmation of summary-state and small-island page ranges

Read Web first when you need current official support or updated numbering.
