# Vega Rush

Windows 11 optimalizáló AMD Ryzen 3 5300U + Radeon Vega 6 + 16 GB RAM gépekre. Grafikus felületű PowerShell program, külön telepítés nélkül.

## Funkciók

- **50 biztonságos optimalizálás**, egyenként ki- és bekapcsolhatók:
  - Windows 11 optimalizálás (19)
  - Játék / Fortnite (13)
  - CPU / GPU energiagazdálkodás (9, csak töltős üzemmódra)
  - RAM és háttérfolyamatok (9)
- **Enable All / Disable All / Restore Defaults**: minden módosítás előtt az eredeti érték el van mentve (`%ProgramData%\VegaRush\backup.xml`), és rendszer-visszaállítási pont is készül.
- **Fortnite Performance Mode**: egy gombos játékmód, High prioritás a Fortnite-nak, háttérprogramok bezárása, RAM felszabadítás.
- **FPS-mérés**: átlag, 1% low, 0,1% low, min, max (a PresentMon segítségével), előtte/utána összehasonlítással.

## Használat

1. Töltsd le a `VegaRush.ps1` és a `VegaRush_Inditas.bat` fájlt ugyanabba a mappába.
2. Indítsd a `VegaRush_Inditas.bat` fájlt (rendszergazdai jogot kér).
3. FPS-méréshez tedd a konzolos `PresentMon*.exe`-t a script mellé: https://github.com/GameTechDev/PresentMon/releases

## Megjegyzések

- Egyes beállítások (memória-tömörítés, kernel a RAM-ban) csak újraindítás után lépnek érvénybe.
- A Defender és a Core Isolation szándékosan nincs kikapcsolva.
- A program még nincs végigtesztelve minden Windows 11 verzión; hiba esetén a Napló fület érdemes megnézni.
