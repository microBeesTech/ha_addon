# Changelog

## 1.3.0

- Ogni 6 ore il client VPN controlla tutti i certificati del profilo (blocchi `<cert>` e `<ca>`, compresi gli intermedi della catena) e richiede un nuovo profilo se uno è scaduto, scade prima del controllo successivo o non è leggibile.
- Ogni 5 minuti controlla, tramite l'interfaccia di gestione di OpenVPN su socket Unix locale, che il tunnel sia collegato; dopo 30 minuti continui senza collegamento richiede un nuovo profilo anche con certificati validi.
- Il rinnovo usa gli stessi tentativi dell'avvio (10, a 5 minuti di distanza). Se non riesce, la VPN riparte con il profilo attuale e si riprova al controllo successivo; all'avvio, senza profilo, l'add-on si ferma come prima.
- OpenVPN non è più eseguito con `exec`: lo stop dell'add-on lo chiude esplicitamente; se OpenVPN termina da solo, l'add-on si ferma come prima. Aggiunto il pacchetto `socat` all'immagine.

## 1.2.1

- Il bind API ritenta EADDRNOTAVAIL per un massimo di 120 secondi, senza fallback a wildcard; gli altri errori restano immediati.

## 1.2.0

- Aggiornato `POST /commands` al contratto generico `domain`, `service`, `target.entity_id` e `data`; il vecchio formato `{action, entity_id}` della PoC 1.1.0 non è compatibile.
- Documentato il contratto dei comandi HTTP per i servizi Home Assistant.

## 1.1.0

- Aggiunta un'API PoC locale, disabilitata per impostazione predefinita, per elencare entità e comandare esclusivamente luci tramite Supervisor API.
- Lo script VPN originale è preservato in vpn.sh; l'opzione vpn_enabled mantiene l'avvio VPN attivo per impostazione predefinita.
