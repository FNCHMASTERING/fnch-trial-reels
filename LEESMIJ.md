# FNCH trial reels – automatisch plaatsen via GitHub Actions

Plaatst trial reels (alleen niet-volgers) volgens `schema.tsv`, gratis in de cloud.
De Mac hoeft niet aan te staan.

- `schema.tsv` – wat wanneer (Amsterdam-tijd): `datum<TAB>tijd<TAB>video<TAB>bijschriftnummer[<TAB>OPNIEUW]`
- `bijschriften/N.txt` – de captions
- `drive-links.tsv` – Google Drive-link per video (Instagram haalt de video daar op; delen = "Iedereen met de link")
- `geplaatst.tsv` – wat al online staat. Wordt na elke plaatsing automatisch bijgewerkt en gecommit.
- `.github/workflows/trialreels.yml` – draait elke 15 min tussen ±10:00 en 21:00.

## Tegen dubbel posten
1. Een regel uit het schema die al in `geplaatst.tsv` staat, wordt nooit opnieuw gedaan.
2. Een video die ooit al geplaatst is, wordt overgeslagen, tenzij je in kolom 5 `OPNIEUW` zet
   (voor bewust hergebruik met een nieuw bijschrift).
3. Nooit twee runs tegelijk (concurrency).

## Geheimen
Het Instagram-token staat **alleen** als GitHub Secret `IG_ACCESS_TOKEN` (plus `IG_USER_ID`),
nooit in deze repo. Het token is 60 dagen geldig: vernieuwen = secret overschrijven.

## Handmatig testen
Actions › Trial reels plaatsen › Run workflow › kies `controleer` (token testen) of `proef` (laat zien wat er nu zou gebeuren).
