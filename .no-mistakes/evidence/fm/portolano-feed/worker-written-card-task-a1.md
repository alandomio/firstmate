## Cosa è stato chiesto

Capire perché l'importatore CSV della WebApp scartava in silenzio le righe con nomi accentati (ticket GOP-7). Era un'indagine (scout): il risultato è un report, non una modifica già rilasciata.

## Cosa è stato trovato o cambiato

- Sintomo: le righe con caratteri accentati (à, è, ò…) sparivano dall'import senza errori né avvisi.
- Causa: `importer/csv_reader.py` apre i file con `encoding="ascii"` e `errors="ignore"`, in uso dal commit `abc123`. Con `errors="ignore"` i byte non ASCII vengono buttati via senza segnalarlo, e le righe che ne risultano corrotte vengono scartate.
- Misurato su un export di esempio: 412 righe scartate su 10.000. Con la correzione applicata, 0 righe scartate.

## Correzione o soluzione temporanea

- Aprire i CSV con `encoding="utf-8-sig"` (legge l'UTF-8 e toglie il BOM che Excel aggiunge in testa al file) al posto di `ascii` + `errors="ignore"`.
- Aggiungere il test di regressione `tests/test_csv_reader.py::test_accents`.
- La correzione è proposta nella MR qui sotto. Alla data della card il merge e il rilascio non risultano verificati.
- In generale: non usare `errors="ignore"` sulla lettura dei file in ingresso, perché nasconde la perdita di dati. Meglio un errore esplicito.

## Link

- Ticket: GOP-7
- MR: https://gitlab.com/grp/WebApp/-/merge_requests/3

Project: webapp
Date: 2026-12-05
Refs: GOP-7, https://gitlab.com/grp/WebApp/-/merge_requests/3
