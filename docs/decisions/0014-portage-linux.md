# 0014 : choix structurants du portage Linux

- Statut : décidé, avant le PRD du portage ; amendé le 2026-11-20 (P1 à P12)
- Date : 2026-11-20
- Source : audit `docs/research/2026-11-20-audit-portage-linux.md`, section 14. Arthur a validé les treize recommandations et ajouté une exigence (D14).

Chaque décision renvoie aux constats de l'audit qui la fondent. Les décisions D3, D4, D6, D7, D13 et D14 touchent le contrat produit (outils, sécurité, politique) ; les autres fixent l'architecture.

## D1. Périmètre de la première version

- GNOME (Mutter) est l'environnement de référence : chaque gate Linux y tourne.
- KDE (KWin) et wlroots (sway, labwc, Hyprland, niri) entrent dans le même PRD. Sous wlroots, le mode arrière-plan n'est pas garanti : aucun protocole ne donne l'ordre d'empilement des fenêtres (audit 4.3).
- X11 natif et COSMIC restent hors de la première version. Sous GNOME, les applications Xwayland passent par le compositeur comme les autres (audit 4.5).

## D2. Extension GNOME Shell

- Obligatoire pour le mode arrière-plan. Les modes a11y et vision fonctionnent sans elle, avec un fonctionnement réduit que le serveur annonce : RemoteDesktop, ScreenCast et AT-SPI.
- Embarquée dans le binaire, à la même version, installée et activée par une commande explicite `neo-compute setup`, jamais au démarrage du serveur. L'installation demande une reconnexion sous Wayland (audit 10).
- Elle n'accepte que les appels du serveur, vérifiés par `GetConnectionUnixProcessID`. Le serveur vérifie de son côté que le nom appartient au propriétaire de `org.gnome.Shell` (audit 11).
- Sous KDE, un script KWin chargé à chaque session par `/Scripting` tient le même rôle, sans rien installer (audit 4.2).

## D3. API privées des compositeurs plutôt que portails

- Par défaut : `org.gnome.Mutter.RemoteDesktop` et `ScreenCast`, KWin EIS, `ScreenShot2` et scripting, sans dialogue. C'est la parité avec `SendInput`. Le portail ne donne ni liste de fenêtres ni mode arrière-plan, et un dialogue interromprait les evals sans surveillance.
- L'entrée passe par le protocole EI, que Mutter, KWin et le portail RemoteDesktop fournissent tous par `ConnectToEIS`. Si GNOME réserve un jour ces API au portail (gnome-shell #3943), seule l'obtention du descripteur change.
- Le portail est le repli pour COSMIC et les compositeurs inconnus.
- La protection reste celle de Windows : kill switch, politique par application, indicateur.

## D4. Lecture de l'entrée physique (FR-12)

- Jamais le groupe `input` par défaut : il donne la lecture de tous les claviers.
- GNOME : l'extension lit le périphérique d'origine de chaque événement. C'est la première sonde du portage, et le mode arrière-plan comme l'entrée réelle (D14) en dépendent.
- X11 : `sourceid` des événements bruts XI2 (mesuré, audit 4.5).
- KDE : raccourci de pause par kglobalaccel, et détection par soustraction des frappes que le serveur a lui-même injectées.
- wlroots : evdev, sur activation explicite et déclarée par l'utilisateur.

## D5. Nom D-Bus d'Orca

Le serveur ne prend jamais `org.gnome.Orca.KeyboardMonitor` : un lecteur d'écran lancé ensuite ne pourrait plus le prendre. La position du pointeur vient de l'extension sous GNOME (0,21 ms mesuré) et du script KWin sous KDE (`workspace.cursorPos`, à mesurer).

## D6. `registry_read`

Absent de `tools/list` sous Linux. Il ne fait pas partie des 17 outils de `computer_toolset_20260801`. Un lecteur dconf natif pourra venir plus tard comme outil séparé, si les evals en montrent le besoin.

## D7. Textes et identifiants

- Les descriptions des outils ajoutés et les `instructions` MCP sont propres à chaque OS, choisies à la compilation. Les 17 outils restent identiques à `tests/fixtures/toolset_20260801.json`.
- Les identifiants de fenêtre restent des entiers affichés en hexadécimal. Le backend Linux fait correspondre ces entiers aux identifiants du compositeur dans une table de session (UUID KWin, id Mutter, id de toplevel). Le contrat ne change pas.

## D8. Politique et audit

- Politique : `$XDG_CONFIG_HOME/neo-compute/policy.json` ; audit : `$XDG_STATE_HOME/neo-compute/audit.jsonl`.
- Une application s'identifie par son identifiant d'application : le `.desktop`, lu dans le cgroup systemd `app-gnome-<id>-<pid>.scope` comme le fait le portail, ou l'identifiant Flatpak. S'y ajoute le chemin de `/proc/<pid>/exe`. Jamais par `comm`, tronqué à 15 caractères et modifiable par le processus.
- Les listes par défaut sont à refaire pour Linux : gestionnaires de mots de passe, terminaux (Paneflow compris), éditeurs de code.

## D9. Saisie des caractères absents de la disposition (GNOME)

- Aucun caractère n'est perdu en silence. Chaque caractère est vérifié contre la disposition que publie le clavier EI avant l'envoi ; Mutter abandonne sans erreur un keysym absent (audit 4.1).
- La saisie Unicode d'IBus (Ctrl+Maj+U) est à sonder sur une vraie session. Si elle couvre GTK, Qt et Chrome, elle sert de voie sans effet de bord.
- Sinon, le presse-papiers de la session RemoteDesktop, en sauvegardant puis restaurant tous les formats du presse-papiers de l'utilisateur.
- `RemoteDesktop.SetKeymap` n'est jamais appelé : il fait planter Mutter 51.1 (audit 4.1).

## D10. Capture sous GNOME

- La capture par l'extension est à sonder d'abord (`Meta.WindowActor`, pixels transmis par memfd) : sans PipeWire, sans indicateur de partage, compatible avec un binaire statique.
- ScreenCast avec libpipewire chargée à l'exécution sert de repli. Il est aussi la seule voie qui fait redessiner un client recouvert (audit 4.1).
- Pas de client PipeWire natif.

## D11. Indicateur de partage d'écran de GNOME

Si l'extension capture, il ne s'allume pas. Quand ScreenCast sert, il est accepté, et un clic de l'utilisateur sur cet indicateur coupe le flux. Le serveur traite cet arrêt comme une pause du kill switch : c'est un geste physique.

## D12. Gate de bascule vers Rust

La condition 3 de `0001-zig-vs-rust.md` s'étend à la couche des bibliothèques C sous Linux : threads et tampons de PipeWire, durée de vie des descripteurs de fichiers. D-Bus, Wayland, X11 et EI sont parlés en Zig natif, à partir de descriptions XML épinglées et générées comme les liaisons Win32 (audit 8).

## D13. Activation de l'accessibilité

- S'abonner aux événements AT-SPI fait écrire `toolkit-accessibility=true` par at-spi2-core 2.62. C'est accepté, et `setup` le signale. Le serveur ne remet jamais la clé à `false`.
- `app_launch` ajoute `--force-renderer-accessibility` aux navigateurs Chromium et aux applications Electron qu'il lance. Coût mesuré : 20 à 45 % de processeur en plus pour Chrome sur une page animée, avec un écouteur.
- Face à un Chrome lancé sans ce drapeau, `ui_tree` en donne la cause et propose de le relancer par `app_launch` (FR-06).

## D14. Souris et clavier réels sous GNOME

Exigence ajoutée par Arthur. Sous GNOME, l'agent pilote la vraie souris et le vrai clavier : les 17 outils du toolset, entrées tenues comprises, envoient des événements qui traversent le compositeur comme ceux d'un périphérique physique.

Raison : une passe visuelle a souvent besoin d'un vrai comportement de souris et de clavier, par exemple un survol, un glisser-déposer, un canevas, un raccourci global ou une application sans arbre d'accessibilité. agent-desktop refuse toute commande de pointeur sur une application Wayland, faute de connaître la position des fenêtres (`crates/linux/src/input/deliver.rs:39-79`). computer-use-linux passe par uinput, qui exige un accès à `/dev/uinput`.

Ce que l'audit a mesuré et ce que l'implémentation doit respecter :

- Transport : le canal EI de la session RemoteDesktop de Mutter. Son pointeur absolu couvre chaque écran sans flux ScreenCast. `NotifyPointer*` sert de repli. Position exacte au sous-pixel ; 0,3 à 0,4 ms de l'injection à l'événement reçu par l'application ; boutons 272, 273, 274 ; défilement continu et par crans (audit 4.1).
- Visée :
  - sur l'image, coordonnées de capture converties en coordonnées logiques par l'échelle de l'écran (pixel = logique × échelle, mesuré à 1,5 et 2) ;
  - sur un élément de l'arbre, rectangle de la fenêtre donné par l'extension, plus coordonnées AT-SPI relatives à la fenêtre (audit 5.2). L'écart entre le cadre Mutter et l'origine des coordonnées `WINDOW` d'une fenêtre à décorations côté client reste à mesurer.
- Pièges mesurés :
  - un clic sans mouvement préalable dans une session neuve est perdu : un mouvement précède toujours le premier clic ;
  - la première touche après `Start` est perdue : la session est amorcée avant la première action ;
  - un keysym absent de la disposition est abandonné en silence (D9).
- Entrées tenues : Mutter relâche tout en 0,65 à 3 ms quand le client meurt ou se déconnecte, mais pas quand il est figé (SIGSTOP). Le serveur relâche lui-même sur SIGINT, SIGTERM, SIGHUP, à l'EOF, à l'annulation et sur erreur (FR-07, moins de 50 ms).
- Sécurité :
  - classe d'interférence `input` : réservé au mode avant-plan et refusé en mode arrière-plan (décision 0013) ;
  - refusé quand `org.gnome.ScreenSaver.GetActive` vaut `true`, car l'entrée injectée atteint l'invite de déverrouillage (audit 4.1) ;
  - le kill switch par entrée physique (D4) doit exister avant que l'entrée réelle soit livrée.
- Preuves attendues :
  - les équivalents des checks `mouse`, `keyboard`, `release` et `kill-*` de `selftest` sur un gnome-shell sans écran, avec une fixture GTK 4 et une page Chrome qui enregistrent survol, glisser-déposer et frappes ;
  - une passe contrôlée sur une vraie session, lancée par Arthur.
- Non mesuré : les unités de la région absolue EI à une échelle fractionnaire.

## Amendement du PRD Linux

- Date : 2026-11-20
- Source : points de contrat P1 à P12 du PRD `tasks/prd-linux-port.md` (section « Décisions de contrat proposées »). Arthur a validé le 2026-11-20 les recommandations faites pour P1, P3, P9, P10 et P12 (« Ok vas-y »). Le même jour, pendant US-067, il a répondu « Valider » à chacun des sept autres points, P2, P4 à P8 et P11, posés un par un avec leur preuve : chacun est décidé tel que le PRD le propose.

### P1. Entrée réelle sous GNOME

- L'entrée réelle exige l'extension, seule source du kill switch par entrée physique (D4, D14). Sans elle, les outils d'entrée sont refusés et le message renvoie à `neo-compute setup`.
- Si l'extension disparaît pendant une session (désactivée, Shell redémarré), le serveur le voit à la perte du propriétaire de `org.neocompute.Shell1`, relâche les entrées tenues en moins de 50 ms et se met en pause. Sans cela, le kill switch pourrait tomber en silence pendant une action.

### P2. Kill switch sous KDE

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- Le kill switch se déclenche sur un mouvement physique du pointeur, détecté en retirant de la position du curseur la dernière position absolue que le serveur a injectée (D4), et sur le raccourci de pause pris par kglobalaccel. Le serveur refuse d'injecter la combinaison de ce raccourci.
- Un Échap physique ne déclenche rien : KWin ne donne les touches qu'au nom d'Orca, que D5 interdit de prendre (audit 4.2).
- La détection par soustraction (A41) reste à valider sur une vraie session Plasma par US-105, avant US-107.

### P3. Entrée réelle sous wlroots

- L'entrée réelle n'est possible qu'avec `--physical-input evdev`. Cette lecture ne porte que sur les souris et les pavés tactiles, jamais sur un clavier : lire les claviers donnerait toutes les frappes de l'utilisateur. Un nœud qui annonce des touches de clavier n'est pas lu, même marqué pointeur.
- Un mouvement physique de plus de 8 px met en pause, comme sous Windows. Un Échap ne déclenche rien, comme sous KDE.
- Le réarmement se fait par un clic physique sur le libellé « en pause » : le libellé ne reçoit les clics que pendant une pause, et le clic ne compte que si evdev rapporte un appui physique dans les 50 ms. Un pointeur virtuel ne crée aucun événement evdev (A42), donc aucun programme ne peut réarmer le serveur.
- Écart avec la recommandation : un raccourci de sway qui lance `neo-compute rearm` était proposé. Il est écarté, car l'agent pourrait lancer cette commande par l'outil Bash de Claude Code, et un raccourci de sway se déclenche aussi sur un clavier virtuel.
- Le mode arrière-plan reste refusé sous wlroots (D1).

### P4. `neo-compute setup`

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- `neo-compute setup` installe l'extension embarquée dans son dossier (`~/.local/share/gnome-shell/extensions/<uuid>/`) et l'ajoute à la clé `org.gnome.shell enabled-extensions`. `neo-compute setup --uninstall` retire ce dossier et cette entrée de la clé.
- Elles ne modifient rien d'autre (FR-54), et le serveur ne les appelle jamais au démarrage (D2).

### P5. Selftest hors de la session réelle

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- Sous Linux, `selftest` refuse la session réelle sans `--real-session`, réservé à Arthur. Huit des neuf incidents de l'audit viennent de sondes qui ont touché la session réelle (audit 12).

### P6. Versions prises en charge

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- GNOME 50 et 51, Plasma 6.8, sway 1.12, labwc 0.20 : les versions installées et mesurées (audit 1.2). GNOME 50 est celui d'Ubuntu 26.04 LTS (audit 1.1).
- Une session X11 est refusée avec un message (D1).

### P7. Format de distribution

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- glibc 2.28 en lien dynamique, pour x86_64 et aarch64. libpipewire et libxkbcommon sont chargées à l'exécution par `dlopen`.
- musl statique interdit le `dlopen`, et le lien direct de bibliothèques système en ciblant 2.28 échoue sur `stat64@GLIBC_2.33` (audit 10, mesuré).

### P8. Listes de politique Linux par défaut

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- Niveau `deny` : les gestionnaires de mots de passe KeePassXC, Bitwarden, 1Password et Proton Pass.
- Niveau `click` : les terminaux GNOME Terminal, Ptyxis, Konsole, kitty, Alacritty, foot, WezTerm, Ghostty, xterm et Paneflow, et les éditeurs de code VS Code, Cursor, Windsurf et Zed, comme la liste `shells` de Windows.
- Une entrée correspond par identifiant d'application ou par nom d'exécutable, sans tenir compte de la casse (D8).

### P9. Filtre seccomp et refus de sécurité

- Le filtre seccomp du serveur interdit les sockets `AF_INET`, `AF_INET6` et `AF_PACKET`, ainsi que `execve`, `execveat`, `ptrace`, `process_vm_readv` et `process_vm_writev`. Il est posé au démarrage, après la création du lanceur et du gardien, et avant tout fil. Sous wlroots, le gardien pose le même filtre sur lui-même.
- Sur chaque famille, le serveur refuse d'agir sur une fenêtre d'un autre uid, pendant un dialogue système modal (polkit) et sur un écran verrouillé.

### P10. Aucune exécution par le serveur

- En mode serveur, neo-compute n'exécute aucun programme lui-même. Le filtre de P9 le garantit dans le noyau, et le test du build qui borne les sites de création de processus reste une seconde défense.
- Seul `app_launch` fait exécuter une application, sans shell, par un processus lanceur créé au démarrage, sans filtre : une application lancée par le serveur filtré hériterait du filtre et n'aurait pas de réseau (`seccomp(2)`).
- Le serveur ne passe au lanceur qu'un identifiant `.desktop`, des chemins absolus ou des URI, et un drapeau d'accessibilité Chromium. Le lanceur lit lui-même l'entrée et construit la commande, et il rejette tout autre message.

### P11. Évals Linux

- Réponse d'Arthur, 2026-11-20 : « Valider ».
- Les évals Linux tournent dans une session GNOME isolée, jamais sur le bureau réel (P5), avec un harnais en Zig (`tools/evals-linux`) : pwsh est absent de la machine et le témoin C# de `run.ps1` ne se porte pas (audit 9.1, T10).

### P12. Gestes physiques simulés

- `SimulatePhysical` (extension) et `--physical-input simulated` (serveur) n'existent que dans un build `-Dtest-hooks=true` : vrai pour `zig build`, les selftests et le bench, faux pour `zig build release`. Les archives livrées ne contiennent pas ce code, ce que vérifie une recherche dans leurs octets.
- Dans un build de test, ils ne sont acceptés que dans un banc : `NC_SESSION` posé et `XDG_RUNTIME_DIR` sous `/run/user/<uid>/nc-`. Ils remplacent alors la source physique du kill switch, que les bancs sans écran n'ont pas.

## Mesures d'EP-022 (2026-11-20)

Mesurées dans la session `gnome` du lanceur (gnome-shell 51.1 sans écran, `zig build session -- gnome selftest`).

### A30 : échelle temporaire de `DisplayConfig`

- Verdict : **validée**. `ApplyMonitorsConfig` en méthode 1 (temporaire) passe l'écran virtuel Meta-0 (1920x1080) à l'échelle 2, puis 1,5, puis 1. `GetCurrentState` rend chaque fois 1920x1080 en pixels physiques et une taille logique de 960x540, 1280x720 puis 1920x1080 (contrôle `displays`).
- `MonitorsChanged` arrive sur le bus de session après chaque changement ; le backend relit la configuration à l'appel suivant.
- Piège corrigé : une attente D-Bus de 0 ms ne lisait rien de ce qui était déjà arrivé (`sock.waitReadable` renvoyait `Timeout` avant tout `poll`). Le signal n'était donc jamais vu. Une échéance passée fait maintenant un dernier `poll` (test dans `wire/sock.zig`).

### A24 : mécanisme mesuré, verdict en attente

- Correction d'un premier constat. Une première expérience avait conclu qu'un filtre d'événements Clutter ne voyait qu'un mouvement injecté sur vingt. C'est faux : le contrôle `input-classify` montre que le filtre voit chaque événement, 21 mouvements espacés (les 20 du contrôle et le placement initial) et 20 envoyés d'un coup, sans fusion. 20 touches envoyées d'un coup donnent 40 événements clavier et 60 que Clutter dérive (drapeaux répété, méthode de saisie ou synthétique), que l'instrument compte à part.
- Mécanisme retenu (réponse d'Arthur, 2026-11-20 : « Je suis d'accord pour tout ») : l'extension classe chaque **changement du dernier périphérique** (`last-device-changed` de `global.backend`). Un périphérique qui a un nœud (`get_device_node()`) est physique ; ceux d'EI (« Virtual pointer device for seat », etc.) n'en ont pas. Raisons :
  - aucun JavaScript ne tourne sur le chemin de chaque événement du compositeur, où une pause du ramasse-miettes de GJS figerait l'entrée de tout le bureau ;
  - c'est exactement la question du kill switch : pendant que l'agent injecte, le dernier périphérique est virtuel, donc le premier geste physique fait un changement ;
  - la soustraction de D4 est écartée : heuristique (accélération, contraintes du pointeur), et impossible pour le clavier.
- Protocole à séquence : `InputState` rend `seq`, le nombre de changements vers un périphérique physique depuis le chargement de l'extension (jamais remis à zéro), et l'heure Clutter du dernier. `PhysicalInput` porte la nouvelle `seq`. Le kill switch d'EP-024 lit `seq` avant une action et la relit après : un signal perdu ne cache aucun geste.
- Amorçage, règle pour EP-024 : une action commence par une entrée injectée neutre, pour que le dernier périphérique soit virtuel quand le kill switch s'arme (cas d'un utilisateur qui tape déjà quand l'agent commence).
- Le filtre par événement est un instrument de mesure : `CountEvents` et `EventCounts` de `org.neocompute.Shell1.Test`, dans un build `-Dtest-hooks=true` seulement, branché pendant la sonde et jamais pendant le service.
- Critère amendé de US-083 (PRD) : il compte les changements et, par l'instrument, les événements.
- Sur le banc : 21 changements vers les périphériques EI, tous classés injectés, `seq` inchangée ; deux gestes simulés signalés physiques, chacun avec la `seq` suivante (contrôle `input-classify`). La sonde sans uinput dans le banc : 200 changements et 400 événements injectés, tous classés injectés.
- Gestes physiques automatisés (même réponse d'Arthur, qui délègue la passe sur sa session) : `input-probe --real-session --uinput` crée une souris et un clavier uinput (`/dev/uinput` porte une ACL `user:arthur:rw`), dont les événements suivent le chemin des siens (evdev, libinput, Mutter). 60 gestes, chacun après une entrée EI, chacun chronométré jusqu'à son `PhysicalInput` (FR-07 : 50 ms). La sonde confronte aussi les périphériques du seat à `/proc/bus/input/devices` : chaque périphérique à nœud, ses propres souris et clavier compris, doit être classé physique. Les structures, codes et requêtes uinput viennent des en-têtes du noyau livrés avec Zig (translate-c), et n'existent que dans un build avec hooks. Le gnome-shell sans écran du banc n'ouvre pas libinput : il ne voit aucun périphérique uinput, et la sonde le dit.
- Préalable humain : `neo-compute setup`, puis une reconnexion d'Arthur, car GNOME sous Wayland ne charge une extension qu'au démarrage du Shell.
- Passe sur la session d'Arthur (Fedora 45, gnome-shell 51, 2026-11-21, après `setup` et un redémarrage ; `input-probe --real-session --uinput`, 60 s, lancée par Claude sur sa délégation) :
  - changements vers un périphérique EI : 219 (« Virtual pointer device for seat » 120, « Virtual keyboard device for seat » 99), tous classés injectés ;
  - changements vers les périphériques uinput : 60 sur 60 gestes (30 mouvements, 30 touches F15), tous classés physiques (`/dev/input/event30` et `event31`) ;
  - séquence `InputState` de 26 à 86 : exactement les 60 changements physiques (les 26 premiers sont les gestes d'Arthur depuis l'ouverture de session) ;
  - latence de l'écriture uinput au signal `PhysicalInput` : p50 0,80 ms, p95 4,88 ms, max 10,09 ms sur 60, aucun signal manqué (budget 50 ms, FR-07) ;
  - périphériques du seat : chacun des 14 qui ont un nœud est classé physique et connu de `/proc/bus/input/devices`, dont la souris SteelSeries Rival 3 et le clavier SteelSeries Apex 7 TKL d'Arthur ; les deux d'EI n'ont pas de nœud ;
  - instrument par événement : **0 événement compté**, injectés compris, alors qu'il en compte chaque un sur le banc. Le filtre Clutter (`Clutter.Event.add_filter` lié à `global.stage`) ne reçoit rien sur le backend natif de la session réelle ; la cause n'est pas mesurée. La sonde conclut donc « infirmée » sur ce seul point.
- Seconde passe (2026-11-22, après réinstallation et redémarrage ; extension `0.1.0+9b90c17b`) : l'instrument écoute à trois points à la fois, un filtre Clutter pour toute scène, un filtre lié à `global.stage` et le signal `captured-event` de la scène.
  - Unité du kill switch : 220 changements vers EI, tous classés injectés ; 60 gestes uinput sur 60 classés physiques ; séquence de 36 à 96 ; latence p50 0,30 ms, p95 0,77 ms, max 1,05 ms, aucun signal manqué.
  - Instrument : 0 événement aux trois points, sans erreur d'installation.
- Mesure de la cause, prédictions écrites avant la passe (`input-probe --real-session --panel 10`, le pointeur EI au-dessus de la barre du haut, que seul le Shell reçoit ; F15 remise à la fixture) : mouvements comptés > 0, touches 0. Résultat : **200 mouvements sur 200 à chacun des trois points, 0 touche**. Sur le backend natif, aucun point d'écoute d'une extension ne voit un événement que Mutter remet à un client Wayland ; il voit chacun de ceux que Mutter garde pour le Shell. Le gnome-shell sans écran du banc, lui, laisse les trois points voir les événements remis à ses clients. Conséquence : aucune extension ne peut classer un par un les événements remis aux applications sur une vraie session. `last-device-changed` est le seul signal qu'une extension reçoit pour chacun d'eux : le mécanisme par changement de périphérique n'est pas seulement le meilleur, il est le seul possible. L'instrument par événement reste un outil du banc et des événements que garde le Shell.
- Critère de US-083 amendé en conséquence (réponse d'Arthur, 2026-11-22 : « Ok vas-y ») : sur la session réelle, A24 se juge sur l'unité du kill switch et sur le seat ; le classement par événement se juge sur le banc.
- **Verdict : A24 validée.** 100 % des changements vers EI classés injectés (219 puis 220), 100 % des gestes uinput classés physiques (60 sur 60, deux fois), chaque geste signalé au p95 sous 5 ms (budget 50 ms), et chacun des 14 périphériques à nœud de la session d'Arthur, ses souris et clavier SteelSeries compris, classé physique. Sur le banc, chaque événement injecté classé injecté, à chacun des trois points (`input-classify`). US-094 peut s'appuyer sur ce classement.

## Mesures d'EP-023 (2026-11-22)

Mesurées dans la session `gnome` du lanceur (gnome-shell 51.1 sans écran, GTK 4, Google Chrome, `zig build session -- gnome selftest`).

### A33 : lien entre fenêtre et racine AT-SPI

- Verdict : **validée pour GTK 4, pas pour Chrome**. Mutter rend `a11y-dbus-name` et `a11y-object-path` pour la fixture GTK 4 dès que le bus d'accessibilité tourne : la fenêtre se relie à son cadre sans appel (contrôle `ui`, « linked by Mutter's a11y-dbus-name and a11y-object-path »).
- Chrome ne les remplit pas : sa fenêtre se relie par le pid et le titre du cadre (« page by pid and frame title »). Chrome expose un second cadre du même pid, la bulle « Translate this page? » (rôle `ALERT`), d'un autre titre : il ne crée pas d'ambiguïté. Deux cadres du même pid et du même titre donnent le message de US-086 sans lecture (test `two frames of one process` dans `atspi/access.zig`).

### A32 : coordonnées d'écran des éléments

- Verdict : **validée**. Origine du cadre de la fenêtre (extension, en pixels logiques) plus coordonnées AT-SPI `WINDOW`, converties en pixels physiques par la disposition des écrans : sur 20 contrôles et étiquettes de la fixture, chaque centre tombe dans le rectangle que la fixture écrit (origine du tampon plus coordonnées de sa surface), avec un écart de 0 px aux échelles 1, 1,5 et 2 (contrôle `ui-coords`).
- Les coordonnées `WINDOW` de GTK 4 partent du cadre, ombre exclue : le tampon d'une fenêtre à décorations côté client commence 14 px à gauche et 12 px au-dessus, ce qui est l'écart entre le tampon et le cadre de l'extension.
- À l'échelle 2, la fixture (1000x800 logiques) dépasse l'écran de 960x540 : `ui_tree` élague ce qui est sous le bord, et le contrôle cherche chaque élément par `ui_find`, qui rend aussi le rectangle d'un élément hors écran.

### Autres mesures d'EP-023

- `ui_tree` : fixture p95 8,8 ms (budget 50), page Chrome p95 5,0 ms (budget 120) sur 20 appels.
- GTK 4 : `Cache.GetItems` ne rend que les objets déjà exportés (2 avant une première lecture, 113 après) ; il ne sert que quand chaque élément y a tous ses enfants. Chrome répond `UnknownMethod` au chemin du cache.
- Cache client par événements (`atspi/cache.zig`) : un élément lu reste connu (nom, états, enfants) jusqu'à un événement dont il est la source, au plus 2 s. Un arbre Chrome de 287 nœuds passe de 9,5 ms à 3 ms de processeur (Debug), et l'attente de `ui_find` sur la page qui réécrit 20 textes à 20 Hz de 9,5 % à 2,4 % d'un cœur (budget 5 %). Chrome envoie ses événements par salves espacées de plus de 100 ms (un calme de 100 ms suffisait à réarmer l'attente à chaque salve) : l'attente double l'écart entre ses recherches tant que les changements continuent, jusqu'à 250 ms, et repart de 100 ms après 250 ms de calme.
- Application arrêtée par SIGSTOP : `{partial: timeout}` en 203 ms (budget 250) ; après un premier délai dépassé, les étapes suivantes de la même lecture n'attendent que 10 ms.
- La liste d'une DropDown GTK 4 accepte `SelectChild` et marque la ligne sans changer la valeur de la DropDown : le verdict compare l'étiquette affichée par la DropDown et celle de la ligne, et rend « contredit ».
- GTK 4 : `ScrollTo` est refusé et les lignes d'une `ListBox` n'ont pas `listitem.scroll-to` ; le défilement écrit la valeur de la barre de défilement du conteneur (`scroll`, `scroll_into_view` par le conteneur).
- Le champ mot de passe GTK 4 a les actions `activate` et `peek` ; `invoke` prend `activate`, et l'icône « Show Text » du champ répond le refus de Peek.
- Revue d'EP-023 : GTK 4 met à jour les rectangles de ses éléments à la trame suivante. Sous charge (moyenne de charge 13), une ligne lue juste après le dernier incrément d'un défilement paraissait encore hors vue, et `scroll_into_view` concluait « au bout de sa course » (1 passe sur 2) : l'élément est relu après l'attente finale.
- Revue d'EP-023 : une lecture coupée par ses bornes (6 000 éléments, 64 niveaux) est marquée tronquée, et la recherche des champs mot de passe d'un tel arbre échoue : un champ au-delà n'aurait pas été masqué. Le texte d'un élément situé sous un champ mot de passe n'est jamais demandé, et seuls le focus, l'écriture et le défilement atteignent un tel élément : toute autre action répond le refus de Peek.
