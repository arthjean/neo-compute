# 0014 : choix structurants du portage Linux

- Statut : décidé, avant le PRD du portage ; amendé le 2026-11-20 (P1 à P12), le 2026-11-22 (D9, renvoi d'un critère de US-094), le 2026-11-29 (D10, D11 : capture GNOME par ScreenCast, US-096 réécrite) et le 2026-11-30 (Plasma imbriqué pour EP-027, gardien de relâche EI, source physique exacte sous KDE, mesures de US-129, US-130 et d'EP-029)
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

Amendé le 2026-11-22 (« Amendement du 2026-11-22 » ci-dessous). Texte d'origine : la saisie Unicode d'IBus (Ctrl+Maj+U) si elle couvre GTK, Qt et Chrome, sinon le presse-papiers de la session RemoteDesktop, sauvegardé puis restauré.

- Aucun caractère n'est perdu en silence. Chaque caractère est vérifié contre la disposition que publie le clavier EI avant l'envoi ; Mutter abandonne sans erreur un keysym absent (audit 4.1).
- Un texte que la disposition couvre part par ses touches. Un texte auquel elle manque un caractère part en entier par la méthode de saisie de GNOME Shell, comme IBus remet un caractère composé : `commit` pour le texte, `forward_key` pour Entrée et Tab. Ni Ctrl+Maj+U, ni le presse-papiers.
- Sans champ de texte Wayland qui a le focus de saisie, ou quand l'interface du Shell a le focus, rien n'est envoyé et l'outil le dit. Une application X11 sous Xwayland reçoit seulement les caractères de la disposition.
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

- Le filtre seccomp du serveur interdit les sockets `AF_INET`, `AF_INET6` et `AF_PACKET`, ainsi que `execve`, `execveat`, `ptrace`, `process_vm_readv` et `process_vm_writev`. Il est posé au démarrage, après la création du lanceur et du gardien, et avant tout fil. Sous wlroots, le gardien pose le même filtre sur lui-même. Sous KDE, le gardien est celui de l'entrée EI (amendement du 2026-11-30, « Gardien de relâche EI »).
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

## Amendement du 2026-11-22

- Source : sondes A26 et A26 bis d'EP-024 (« Mesures d'EP-024 »). Arthur a validé le 2026-11-22 les deux recommandations (« Ok vas-y »).

### D9 : la méthode de saisie de GNOME Shell

- A26 est infirmée : KTextEditor (KWrite, Kate) insère chaque caractère composé par Ctrl+Maj+U avant le précédent, et GTK 4 a perdu un caractère sur 4 séquences sur 77. A26 bis est validée dans GTK 4, Qt 6, KTextEditor, Chrome et foot.
- La voie retenue ne dépend ni du moteur IBus de l'utilisateur ni de son presse-papiers, n'écrase aucune sélection et ne laisse rien dans un historique de presse-papiers. Elle remplace les deux voies d'origine de D9 ; US-092 ne dépend plus de US-098.
- Un même appel ne mêle jamais touches EI et méthode de saisie. Mutter 51.1 passe chaque touche EI par IBus, de façon asynchrone (`process_key_event_async` dans `js/misc/inputMethod.js`), alors que `commit` et `forward_key` entrent tout de suite dans la file d'événements de Clutter (`clutter_input_method_put_im_event`, `clutter_event_put`). Un caractère validé pourrait donc doubler une touche envoyée avant lui.
- Mutter envoie le `commit_string` de text-input-v3 dès l'événement, puis le `done` depuis une source idle de priorité `CLUTTER_PRIORITY_EVENTS + 1` (`meta_wayland_text_input_focus_defer_done`). Un client applique un seul `commit_string` par `done`, si bien que deux envois avant un même `done` n'en laissent qu'un. L'extension ne répond donc qu'après une source idle de priorité `G_PRIORITY_DEFAULT_IDLE`, qui passe après ce `done`. Source : Mutter 51.1, `src/wayland/meta-wayland-text-input.c` et `clutter/clutter/clutter-input-method.c`.
- Entrée et Tab restent des touches, relayées par `forward_key`. Envoyés en `commit` (« \n », « \t »), ils entrent tels quels dans un champ d'une ligne GTK et dans un `QLineEdit`, et se perdent dans un `<textarea>` de Chrome et dans KWrite (5 essais par champ). En touches, chaque champ réagit comme à une touche : retour à la ligne dans une zone de texte, activation d'un champ d'une ligne, Tab qui passe au contrôle suivant, comme sous Windows.
- Qt met une touche reçue en file pour un tour suivant de sa boucle, mais applique un `commit` à sa lecture : dans le selftest, un retour à la ligne est arrivé après les deux caractères qui le suivaient (« c中\n文d »). `ForwardKey` ne répond donc qu'une fois le client passé à un nouvel état : son texte autour du curseur (`getSurroundingText()`, méthode publique de la méthode de saisie du Shell) ou son focus a changé, 150 ms au plus pour un champ qui ne rapporte ni l'un ni l'autre (une activation sans texte). Ensuite, 20 textes de 6 lignes sur 20 sont exacts dans un `QPlainTextEdit`, en 56 ms par appel au médian. GTK 4 ne rapporte pas de nouveau texte autour du curseur après ces touches (6 sur 6 sans réponse dans le selftest) : chacune y coûte les 150 ms, et l'ordre tient, car GTK traite touches et `commit` dans l'ordre de leur arrivée (contrôle `type-unicode`).
- Le type du champ (`_purpose`, champ privé) n'est pas lu : l'audit ne garde que la longueur du texte tapé (`text_len`), quel que soit le champ.

### US-094 : le libellé absent des captures

- Le critère « le libellé est absent de toute image rendue par `screenshot` et `zoom` » ne peut se prouver sans la capture, qu'apporte US-096. Il y passe tel quel, avec le contrôle `capture-no-label`, et US-096 dépend de US-094. Le contrôle `capture-no-indicator` d'EP-025 porte sur l'indicateur de partage d'écran de GNOME, non sur ce libellé : il ne le prouvait pas.

## Amendement du 2026-11-29

- Source : A25 infirmée (« Mesures d'EP-025 »), puis la mesure de US-097. Arthur a validé le 2026-11-29 la recommandation de réécrire US-096 en « capture GNOME complète par ScreenCast » plutôt que de l'annuler (« Ok vas-y »).

### D10 : ScreenCast est la voie de capture

- GJS n'atteint les pixels de l'extension qu'après un encodage PNG (361,5 ms au p95 pour un écran 1920x1080, budget de 30 ms) : l'extension ne capture pas. `screenshot`, `zoom` et `ui_tree marks` passent par ScreenCast et libpipewire dans tous les modes, avec ou sans extension (US-097). Les crochets de test `CaptureScreen` et `CaptureWindow` de l'extension restent l'oracle des selftests : l'image que le Shell rend de sa scène est comparée aux pixels du flux (contrôle `capture-oracle`).
- Écartées : une bibliothèque native chargée dans le Shell pour lire les pixels sans PNG (du code natif hors du binaire unique, dans le compositeur, dont un plantage emporte la session), et l'option `is-recording` de `RecordMonitor` (le flux échapperait au clic sur l'indicateur, et Arthur perdrait le geste physique de D11).

### D11 : l'indicateur allumé est voulu

- Tant qu'un flux est ouvert, l'indicateur de partage d'écran de GNOME est allumé : Arthur voit que le serveur regarde l'écran (transparence). Le serveur n'ouvre un flux que pour une capture : la stabilisation seule n'en ouvre aucun. Il ferme ses flux en s'arrêtant, et l'indicateur s'éteint. Le contrôle `capture-no-indicator` devient `capture-indicator` : allumé pendant le partage, éteint après.
- Un changement des écrans (échelle, disposition) ferme les flux d'écran de Mutter. Ce n'est pas un arrêt par l'utilisateur : un `Closed` qui arrive à moins de 3 s d'un `MonitorsChanged`, avant ou après lui, rouvre le flux à la capture suivante sans pause.

### US-094 : le libellé dans les images

- Mesuré (contrôle `capture-label`) : le libellé est dans le flux de l'écran, en action comme en pause. Mutter 51.1 n'exclut aucun acteur du Shell d'un flux d'écran : il copie le plan de balayage, copie la vue, ou repeint la scène en n'en retirant que le curseur (`meta-stream-source-monitor.c`).
- Décision : le libellé reste dans les images, centré dans la barre du haut, hors de la zone de travail. Il n'y cache le contenu d'aucune fenêtre ; seule une fenêtre plein écran, qui couvre la barre, a sous lui 27 px de hauteur cachés dans l'image. Le masquer pendant chaque capture ferait clignoter l'indicateur à chaque appel et coûterait une image du flux. Le contrôle `capture-no-label` devient `capture-label`.

## Amendement du 2026-11-29 : origine d'un changement de focus (US-101)

- Source : revue d'EP-026. Un clic sur une notification de la cible pendant une action était repris par la garde : le Shell ne donne pas le focus dans ce clic, il crée un jeton d'activation que l'application rend à Mutter plus tard, hors de tout événement d'entrée (`notificationDaemon.js` de GNOME Shell 51), et la garde n'y voyait aucun geste. Arthur a validé le 2026-11-29 la recommandation d'attribuer chaque changement de focus par son origine, et non par une coïncidence dans le temps, règle de la touche comprise (« Ok vas-y »).

### Mesures de `neo-compute token-probe` (Mutter 51.1, GNOME Shell 51.1)

- Notification du notifieur recouvert, sa bannière cliquée par une session RemoteDesktop : la séquence de démarrage du jeton naît pendant le clic (`BUTTON_RELEASE` en cours, horodatage du clic) ; le notifieur prend le focus 7 ms plus tard, hors événement ; la séquence est complétée dans la même milliseconde, après le changement de focus.
- La même notification activée par le code du Shell hors événement : séquence d'horodatage 0, complétée, et Mutter refuse le focus.
- `gtk_window_present` du notifieur recouvert : un jeton du client (identifiant en `_TIME0`), refusé.
- Première fenêtre d'un nouveau processus (le lanceur ne donne aucun jeton) : GTK demande un jeton hors événement, complété 1 ms avant le changement de focus, accepté.
- `Activate` (`Main.activateWindow` par D-Bus) : focus sans événement ni séquence.
- `Meta.Window.get_startup_id()` vaut `null` sous Wayland, et `meta_display_get_startup_notification` est absente de la typelib : les séquences se lisent par `Shell.WindowTracker` (`startup-sequence-changed`), et un changement se rattache au jeton complété autour de lui.
- La session `gnome` du lanceur active maintenant `org.gnome.Shell.Notifications`, le service de notifications que le Shell lance à son démarrage dans une vraie session : sans lui, `org.freedesktop.Notifications` n'avait pas de propriétaire.

### Règle

- Un changement de focus pendant un événement d'entrée suit la règle du geste de la décision 0013 : un clic, un toucher, une touche avec Alt ou Super, d'un périphérique physique.
- Un changement hors événement est un geste quand un jeton que le Shell a créé pendant un clic, un toucher ou une touche quelconque d'un périphérique physique a vu sa séquence complétée au plus 100 ms avant lui. Toute touche compte : une touche que reçoit l'interface du Shell (Entrée dans la recherche de la vue d'ensemble) est une commande, pas du texte qui tombe dans une application. Un jeton du client, un jeton du Shell créé hors événement, et une fenêtre sans jeton ne sont pas des gestes : la garde rend le focus.
- Les enregistrements de focus partent dans l'ordre, 20 ms après le premier en attente, une fois complétée la séquence d'un changement hors événement : l'exposition mesurée passe de 1,3 ms à 21,9 ms au pire (budget de 200 ms). Une erreur de classement compte comme un geste.
- Limite acceptée : un jeton de geste complété moins de 100 ms avant un changement sans rapport fait compter celui-ci comme un geste ; c'est le sens sûr (on ne se bat jamais contre l'utilisateur).
- Écartées : l'horodatage des seules activations de notification (des cas particuliers et une fenêtre de temps qui se trompe dans les deux sens), et un critère restreint aux clics qui donnent le focus dans l'événement.
- Preuve : le contrôle `bg-guard-token` (la notification cliquée pendant une action : la souris de l'utilisateur, simulée physique par `SimulatePhysicalDevice` (P12), laisse le notifieur devant avec l'audit `"guard":"user"` ; un clic injecté est rendu).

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

## Mesures d'EP-024 (2026-11-22)

Mesurées dans la session `gnome` du lanceur (gnome-shell 51.1 sans écran, fixture GTK 4, `zig build session -- gnome selftest`, 41 contrôles sur 41 `ok`), puis sur la session réelle d'Arthur (voir « Passe sur la session réelle », à la fin).

### A29 : unités de la région absolue EI

- Verdict : **validée**. Un clic à la coordonnée de capture d'un point du canevas plein écran arrive à 0,00 px logique de ce point aux échelles 1, 1,5 et 2 (contrôle `a29`, 5 points par échelle). La région absolue de Mutter est en coordonnées logiques : le backend convertit les pixels physiques du cœur par la disposition de `DisplayConfig` (`Layout.toLogical`).
- `cursor_position` rend le point visé à 0 px après chacun de 10 `mouse_move`, aux trois échelles (contrôle `cursor`).

### A30 : verrouillage avec le faux GDM

- Verdict : **validée, avec deux constats**. `org.gnome.ScreenSaver.Lock` verrouille gnome-shell sans écran et `GetActive` passe à `true` (contrôle `locked`).
- Le nom `org.gnome.ScreenSaver` n'est qu'un proxy activé par le bus (`/usr/share/gnome-shell/org.gnome.ScreenSaver`), absent du bus d'une session de test. Le Shell sert lui-même l'interface `org.gnome.ScreenSaver` sous son nom `org.gnome.Shell.ScreenShield` (`shellDBus.js`). Le serveur l'appelle et n'accepte `ActiveChanged` que de ce nom : n'importe quel processus peut émettre un signal.
- Verrouiller fait passer le Shell en mode `unlock-dialog`, qui désactive toute extension sans `session-modes`. Le kill switch voit donc l'extension disparaître (P1) : il relâche Maj tenu par `hold_key` en 14 à 16 ms (budget 50 ms), et se met en pause. Les outils d'entrée et `screenshot` répondent le message de session inactive, rien n'atteint la fixture. Après le déverrouillage, l'extension revient, mais le serveur reste en pause jusqu'au raccourci physique.
- Le verrouillage vide le presse-papiers (`screenShield.js`, `lock()`), comportement de GNOME. L'écran verrouillé prend le focus clavier : la fixture ne voit pas le relâchement, mesuré à sa sortie (état EI du serveur).
- `_getLoginSession` échoue sur ce banc, sans logind factice pour `gnome`, mais le verrouillage n'en dépend pas. Le contrôle passe en dernier : seul un mot de passe ou logind déverrouille, et `SetActive` est refusé (FR-61).

### Amorçage, barrières et sessions

- Amorçage d'une session neuve : un mouvement là où est déjà le pointeur, puis F15 (KEY_F15, 185), car la première touche d'une session est perdue. GTK lit F15 comme `Launch6` (XF86Launch6). Les 20 premières touches de 20 sessions neuves arrivent (contrôle `keyboard`).
- Correction d'une mesure d'EP-022 : « le premier mouvement d'un périphérique n'applique que son y » vient en fait des barrières du coin actif. Mutter applique les barrières de pointeur de GNOME aux mouvements absolus EI. Un Shell neuf laisse le pointeur en (0, 0), contre les deux barrières du coin. Depuis là, un mouvement garde un axe : (192, 135) lu (0, 135), puis (192, 0) après un détour d'un pixel. Pousser dans le coin ouvre la vue d'ensemble, qui prend le focus et reçoit les clics suivants.
- Conséquence dans le backend : le premier mouvement d'une action sans bouton tenu part seul, il est relu par l'extension et renvoyé une fois s'il s'est arrêté avant (`sendChecked`). Depuis le coin haut gauche d'un écran, il glisse d'abord de 64 px le long du bord, qui ne croise aucune barrière. Le contrôle `input-classify` d'EP-022 sort du coin de la même façon.
- Un changement d'écrans (échelle) fait remplacer par Mutter les périphériques EI. Sans rien de tenu, le backend ouvre une nouvelle session. Avec une touche ou un bouton tenu, l'action répond « Session d'entrée fermée par GNOME : relance l'action. ».
- Une session que Mutter ferme pendant une action termine cette action par ce message, sans en rouvrir une sous elle (le compteur d'actions de `Control`). L'action suivante ouvre une nouvelle session (contrôle `session-closed`).
- Glisser-déposer GTK 4 : relâché juste après le dernier des 8 mouvements, `left_click_drag` n'a rien déposé dans 10 cas sur 20. Le passage unique du contrôle `drag` l'avait caché ; il a échoué une fois dans le selftest complet. Par les outils bas niveau, 4 sur 12 sans pause ; avec une pause au point d'arrivée avant le relâchement, 20 sur 20 à 10, 25 et 50 ms et 12 sur 12 à 100 ms. Un mouvement de plus au point d'arrivée sans pause ne change rien (3 sur 12) : le glisser que Mutter démarre doit atteindre la cible avant que le bouton remonte. Le backend Linux déclare donc `drag_dwell_ns` (50 ms) que `drag` du core attend avant le relâchement ; un backend qui ne le déclare pas (Windows) relâche toujours aussitôt. Après correction, 20 sur 20 par l'outil, et le contrôle `drag` en exige 10 sur 10.

### Raccourci de réarmement (correction technique de US-094)

- Le PRD demande `Main.wm.addKeybinding`, qui exige un schéma GSettings compilé dans l'extension et une clé de réglage : le serveur n'écrit aucun réglage (FR-54). L'extension prend donc le raccourci par `global.display.grab_accelerator`, puis `Main.wm.allowKeybinding` dans tous les modes. Le signal `accelerator-activated` donne le périphérique : seul un périphérique à nœud (`/dev/input/eventN`) réarme. Un appui injecté par EI atteint la saisie de Mutter et n'est que compté (contrôle `kill-pause`).
- Mutter ne saisit un raccourci qu'une fois : l'extension partage sa saisie entre tous les serveurs qui demandent le même, et la rend quand le dernier s'en va.
- Défaut sous GNOME : Ctrl+Alt+Shift+N, car Ctrl+Alt+Shift+R est `show-screen-recording-ui` de GNOME (réponse d'Arthur, 2026-11-22). `--rearm-key` en choisit un autre ; le serveur le dit sur stderr si GNOME refuse la saisie.

### Kill switch

- Toute touche physique pendant une action met en pause (réponse d'Arthur, 2026-11-22). Le pointeur met en pause au-delà de 8 px (distance euclidienne, comme `hooks.zig` sous Windows) des positions injectées avant l'heure du geste : chaque `PhysicalInput` porte désormais son heure et sa position.
- Mesures : 9 px pendant `left_click_drag`, pause en 0,52 ms (budget 100 ms) ; 8 px, l'action continue. Échap physique pendant `type` de 200 caractères, pause en 0,40 ms après 27 caractères.
- Une séquence `InputState` plus haute que le dernier signal reçu, vue deux fois de suite pendant une action, met aussi en pause : un signal perdu ne laisse pas passer un geste.
- Perte de l'extension (`DisableExtension` pendant `hold_key`) : relâchement en 12 à 16 ms, pause, message de P1 ; pause maintenue après son retour jusqu'au raccourci physique.
- Libellé : `St.Label` dans `uiGroup`, `reactive: false`, `can_focus: false`, en haut au centre de l'écran principal. Un clic sur son centre atteint le canevas plein écran dessous (contrôle `indicator`). Son absence des captures attend la capture d'EP-025 (`capture-no-label`, US-096).

### Relâchement (US-093)

- Maj tenu par `hold_key`, relâché après la fin de stdin en 8,4 ms, SIGINT 8,3 ms, SIGTERM 8,2 ms, annulation 8,3 ms, par le serveur via EI. Après SIGKILL, Mutter relâche en 1,1 à 3,3 ms quand la connexion du serveur meurt. Après une erreur d'outil, le bouton tenu par `left_mouse_down` est relâché 0,7 ms après le début de l'appel.
- Limite : un serveur figé par SIGSTOP garde ses touches, car Mutter n'a pas de minuterie (documenté dans AGENTS.md).

### Politique et fixtures

- Un processus lancé depuis un terminal vit dans le scope cgroup de ce terminal (`app-gnome-paneflow-6566.scope`). Les noms de la politique (D8) le comptent alors comme le terminal : la fixture Python lancée par le lanceur depuis Paneflow est en `click`. Le selftest d'entrée accorde `full` à `python3` par politique, comme le ferait `policy.json`. Sur la session réelle, une application lancée depuis un terminal hérite du niveau du terminal.

### A26 : saisie Unicode d'IBus par Ctrl+Maj+U

Sonde exploratoire (2026-11-22, réponse d'Arthur « Ok vas-y ») dans la session `gnome` du lanceur. Le Shell de la session lance lui-même un `ibus-daemon --panel disable` privé, dont la socket est sous le HOME de la session. Le serveur tape « é ü 😀 中文 » : pour chaque caractère hors ASCII, `key` envoie `ctrl+shift+u`, les chiffres hexadécimaux, puis `space` ; l'espace ASCII est une touche. Le texte reçu est lu dans le journal de la fixture GTK 4 (zone de texte), dans le fichier enregistré par KWrite, dans le journal d'une fixture PySide6, et dans le journal de la page Chrome (champ texte).

- **GTK 4 : validée, avec une course rare.** 73 séquences sur 77 exactes. Les 4 échecs ont la même forme, `ééfc  😀 中文` : la deuxième composition est perdue et le premier caractère répété. Ils tombent sur la première séquence après une prise de focus, avec 50 ms entre les touches. Avec 50 ms d'attente après chaque caractère composé, 30 sur 30 exactes, dont 6 premières séquences sur 6 fixtures neuves.
- **Qt 6 (widgets) : validée.** `QLineEdit` et `QPlainTextEdit` de PySide6 6.11 reçoivent le texte exact, 6 fois sur 6.
- **KWrite (KTextEditor 6.32, Qt 6) : infirmée.** Chaque caractère composé arrive juste, mais KTextEditor insère chaque texte validé avant le précédent et après les touches ASCII qui suivent : `\n\n\n         文中😀üé…`. Le résultat est identique avec 1 s entre chaque caractère : c'est structurel, pas une question de délai. Le défaut est dans KTextEditor, pas dans Qt.
- **Chrome (options par défaut, Wayland) : validée.** 3 séquences sur 3 exactes dans le champ texte de la page.
- **Verdict au sens de US-092 : A26 infirmée pour KWrite.** Le PRD prévoit alors que `type` passe par le presse-papiers de la session RemoteDesktop : US-092 reste bloquée par US-098. Question pour Arthur : traiter KTextEditor (KWrite, Kate, KDevelop) comme une exception de la voie IBus, que le presse-papiers couvrira, ou garder la voie du presse-papiers pour tous.
- La sonde est un pilote Python hors du dépôt, qui parle au serveur en JSON-RPC. Elle n'est pas encore une commande `neo-compute`.

### A26 bis : texte validé par la méthode de saisie du Shell

Sonde exploratoire (2026-11-22, réponse d'Arthur « Ok vas-y »), dans la session `gnome` du lanceur. Au bout de la chaîne d'IBus, GNOME Shell valide un caractère composé par `Main.inputMethod.commit(texte)` (`js/misc/inputMethod.js`), que Mutter remet au client qui a le focus par `text-input-v3` (`commit_string`). La sonde appelait ce même `commit` depuis un point d'accroche de test de l'extension. Depuis la décision, ce sont les méthodes `TextInput`, `CommitText` et `ForwardKey` de `org.neocompute.Shell1`, et le point d'accroche de la sonde est retiré.

Par client, trois cas répétés trois fois : « é ü 😀 中文 » en un envoi, un envoi par caractère (l'espace ASCII par `key`), et l'alternance `a`, « é », `b`, « ü 😀 », `c`, « 中文 », `d`, avec les lettres ASCII envoyées par `key`.

- **GTK 4, Qt 6 (`QLineEdit`, `QPlainTextEdit`), KWrite, Chrome (options par défaut) : validée, 9 sur 9 pour chacun.** KWrite, qui inversait l'ordre par Ctrl+Maj+U (A26), reçoit le texte exact : son défaut porte sur la composition, pas sur le texte validé. Les appels de la sonde étaient espacés de plusieurs millisecondes ; le code de Mutter montre que, sans cet espace, touches EI et `commit` ne gardent pas leur ordre, d'où la règle d'un seul canal par appel (amendement du 2026-11-22).
- **Terminal (foot) : validée.** Le texte arrive exact.
- **Détection du champ : validée.** Un bouton qui a le focus, ou une toile sans méthode de saisie, laisse `currentFocus` nul : rien n'est envoyé. La recherche de la vue d'ensemble prend aussi ce focus : l'extension refuse quand le Shell a le focus clavier ou un mode modal.
- **Non mesuré :** une appli XWayland. La session `gnome` du lanceur tourne sans Xwayland (`--no-x11`). Une application X11 n'a pas ce focus : elle reçoit le refus de l'outil.

Mesures de la voie implémentée (contrôles `type-unicode` et `type-toolkits` du selftest GNOME, puis exploration par le serveur) :

- « é ü 😀 中文 », « aé b😀\nc中文\td » (Entrée et Tab par `ForwardKey`) et 50 alternances de « a » et « é » sont exacts dans GTK 4. AT-SPI relit le champ. `key x`, `type é` puis `type y`, enchaînés sans pause, arrivent dans l'ordre 10 fois sur 10.
- Un champ qui perd le focus après 1, 3 ou 7 insertions (fixture `--steal-focus-after`) : l'outil répond « Saisie interrompue après <n> caractère(s) », et <n> est exactement ce que le champ a reçu, 5 fois sur 5 à l'exploration.
- Refus avant tout envoi sur un bouton et dans la vue d'ensemble, avec les textes du PRD.

### Bench

- `transport.serialize` passait de 4,9 à 6,2 µs avec du code ajouté ailleurs dans le binaire, à code mesuré identique (tailles de symboles égales, comparaison alternée avec une copie de `HEAD`). Seule l'adresse de `Transport.step`, où le dispatcher est inliné, changeait (décalée de 16 octets au lieu d'alignée sur 64). `step` est alignée sur une ligne de cache : 5,1 µs, dans la limite de 110 %.

### Passe sur la session réelle (US-094, 2026-11-24)

`neo-compute selftest --real-session` sur la session d'Arthur (Fedora 45, gnome-shell 51.1, disposition `fr+oss` et IBus Anthy, écran à l'échelle 1, profil d'accélération `default`), après `neo-compute setup` et un redémarrage, l'extension 0.1.0+799301a6 chargée. Lancée par Claude sur la délégation d'Arthur, qui ne touchait ni la souris ni le clavier ; les gestes physiques viennent d'une souris et d'un clavier uinput (`/dev/uinput`, ACL `user:arthur:rw`), qui suivent le chemin des siens (evdev, libinput, Mutter). Sixième passe : `all subtests passed`, code 0, 29 contrôles `ok` et 14 sautés, chacun avec sa raison.

- `mouse` : 20 clics gauches sur le canevas, chacun unique, au plus 1 px logique d'écart ; le premier dans une session neuve, après son mouvement d'amorçage. `mouse-buttons`, `drag` (10 dépôts sur 10), `hover`, `scroll`, `cursor`, `a29` et `session-closed` `ok`.
- `keyboard` : `a`, `;`, `ctrl+a`, `shift+Tab` reçus avec leurs keysyms et modificateurs, la première touche de 20 sessions neuves reçue 20 fois. `type` : 200 caractères ASCII exacts par les touches de `fr+oss`.
- `release-*` : Shift tenu par `hold_key`, relâché 9,29 ms après la fin de stdin, 9,23 ms après SIGINT, 9,66 ms après SIGTERM, 8,94 ms après l'annulation, par le serveur ; 1,06 ms après SIGKILL, par Mutter à la mort de la connexion ; bouton relâché 0,87 ms après une erreur d'outil (budget 50 ms).
- `kill-*` : un mouvement physique de 14 px logiques pendant `left_click_drag` met en pause en 0,52 ms, le glisser répond la pause et relâche son bouton ; 5 mouvements de 3 px laissent le glisser aller au bout. Échap physique pendant `type` : pause en 0,29 ms après 26 caractères. Le raccourci de réarmement injecté par EI est ignoré ; pressé sur le clavier uinput, il réarme.
- `input-classify` : 10 périphériques à nœud dans le seat d'Arthur ; aucune entrée injectée classée physique ; un geste simulé est refusé (« simulated gestures exist only in a test session », P12).
- Sautés : `extension`, `displays`, `extension-lost` et `locked` (l'extension, l'échelle et l'écran verrouillé sont à Arthur), les contrôles AT-SPI (fixtures des sessions de test), `type-unicode` et `type-toolkits` (écrits pour la disposition `us` de la session de test ; la fixture Chrome refuse la session réelle).

Les cinq premières passes ont échoué sur des défauts du selftest, que la session de test ne pouvait pas montrer :

- `input-classify` exigeait un seat sans périphérique physique, vrai seulement sans écran. Sur la session réelle, il exige au moins un périphérique à nœud et le refus d'un geste simulé.
- `kill-mouse` supposait qu'une unité uinput vaut un pixel logique. libinput accélère le mouvement : 9 unités seules déplacent le pointeur de 3 px logiques. Sur la session réelle, le contrôle cherche les unités d'un mouvement seul d'au moins 16 px et d'un mouvement d'au plus 4 px, puis juge chaque verdict sur le déplacement que mesure son `PhysicalInput` depuis la position injectée.
- Le clavier uinput écrivait les quatre touches du raccourci d'un coup. Mutter signale le changement de dernier périphérique depuis une tâche différée (`mtk_idle_add_once`, `src/backends/meta-backend.c` de Mutter 51.1), après les gestionnaires synchrones de l'événement, dont `accelerator-activated`. Le N réarmait donc avant que le changement de périphérique dû au Ctrl ne soit signalé, et ce signal, arrivé pendant l'action suivante, la mettait en pause (cause lue dans `Trip`, que le kill switch enregistre désormais pour chaque déclenchement). Une main laisse au moins 30 ms entre Ctrl et N : le signal part au Ctrl, pendant la pause, et n'agit pas. Le clavier uinput presse donc les touches à 30 ms d'écart.

Durcissement du kill switch, déduit du code et non observé : une lecture du pointeur qu'un mouvement injecté croise est écartée (le mouvement est compté avant son envoi), et la position de référence d'un geste est la position injectée la plus proche parmi celles envoyées dans les 2 ms de son heure, que Clutter donne en millisecondes entières (test unitaire dans `input.zig`).

### Revue d'EP-024 (2026-11-24)

Corrections faites après la sixième passe sur la session réelle, prouvées dans la session `gnome` du lanceur (43 contrôles sur 43 `ok`) et par des tests unitaires, pas encore sur la session réelle :

- Un outil envoie ses événements en plusieurs appels au backend. Le drapeau d'annulation de la requête, le verrouillage et l'abonnement du kill switch sont désormais relus avant chaque événement, et avant chaque cran d'un défilement. Avant, un `left_click` avec `text: "ctrl"` envoyait encore son clic après un déclenchement. De même, un verrouillage pendant la relecture du pointeur laissait partir le clic vers l'invite de déverrouillage.
- Une touche ou un bouton est compté comme tenu avant son envoi : un envoi qui échoue après l'appui est relâché quand même. Un relâchement qui échoue ferme le contexte EI, et Mutter relâche alors ce qu'il tenait.
- Une session ouverte seulement pour lire la disposition (`checkText`) n'est plus amorcée. Un texte refusé n'envoie donc plus F15 avant sa réponse « Aucune touche envoyée ».
- Une connexion du kill switch qui échoue le rendait aveugle, mais il restait armé. Désormais il désarme, relâche et met en pause, comme pour une extension perdue (P1), puis il se reconnecte.
- Un signal unicast passe outre les règles de correspondance. `NameOwnerChanged` n'est donc accepté que du bus, et `ActiveChanged` que du nom unique qui possède `org.gnome.Shell.ScreenShield`. Un nom de l'extension passé à une autre connexion compte comme une perte. Les descripteurs qu'apporte un signal sont fermés.
- L'heure d'un événement Clutter est un compte de millisecondes sur 32 bits, qui repart de zéro après 49,7 jours. Elle est replacée sur l'horloge monotone par différence modulo 2^32 (`eventNs`, test unitaire).

Septième passe `selftest --real-session` sur ce code, le 2026-11-24 à 21:04, lancée par Claude sur la délégation d'Arthur, qui ne touchait ni la souris ni le clavier (binaire Debug, SHA-256 `399cb3986b7b8cb3...`, même extension 0.1.0+799301a6) : `all subtests passed`, code 0, 29 contrôles `ok` et les 14 mêmes sautés.

- `mouse` : 20 clics, au plus 1 px logique d'écart ; `mouse-buttons`, `drag` (10 dépôts), `hover`, `scroll`, `cursor`, `a29`, `session-closed` `ok`. `keyboard` : la première touche de 20 sessions neuves, amorcées, reçue 20 fois ; `type` : 200 caractères exacts.
- `release-*` : 5,29 ms après la fin de stdin, 10,10 ms après SIGINT, 5,67 ms après SIGTERM, 9,98 ms après l'annulation, 1,43 ms après SIGKILL (par Mutter), bouton relâché 1,10 ms après une erreur (budget 50 ms).
- `kill-mouse` : 14 px logiques mettent en pause en 0,52 ms, 5 fois 3 px laissent le glisser aller au bout ; `kill-escape` : pause en 0,27 ms après 26 caractères ; `kill-pause` : le raccourci injecté par EI est ignoré, pressé sur le clavier uinput il réarme en 120,4 ms ; `indicator` `ok`.

### Amendement du critère de réarmement de US-094 (2026-11-24)

Le critère de US-094 nommait `Main.wm.addKeybinding`. Il énonce désormais le comportement attendu : l'extension prend le raccourci sans écrire aucun réglage (FR-54), seul un appui d'un périphérique physique lève la pause (FR-12), et le contrôle `kill-pause` le prouve. Le mécanisme reste `global.display.grab_accelerator` (voir plus haut). Deux raisons le font préférer : le raccourci est un paramètre du lancement (`--rearm-key`), qu'`addKeybinding` ne lirait que dans un réglage GSettings écrit par le serveur, et `accelerator-activated` nomme le périphérique de l'appui, ce qui permet de refuser un appui injecté.


### Canal d'entrée privé du kill switch (2026-11-24)

Décision d'Arthur, après une revue de sécurité du commit d'EP-024. L'extension émettait `PhysicalInput` (type d'entrée, nom du périphérique, heure, position du pointeur) et `Rearm` en signaux diffusés sur le bus de session, à chaque changement de dernier périphérique, même sans serveur lancé. La méthode `Pointer` ne répond qu'au binaire de `trusted-exe`, mais n'importe quel processus du bus lisait la même position dans le signal, alors que Wayland ne la donne à aucun client. Un envoi direct (unicast) n'aurait pas suffi : un moniteur du bus (`BecomeMonitor`, ce qu'utilise `dbus-monitor`) voit aussi les messages adressés à un seul destinataire.

L'extension n'émet donc plus aucun signal :

- Le kill switch crée une paire de sockets `SOCK_SEQPACKET` et en remet un bout à l'extension par `OpenInputChannel(h)`, méthode vérifiée comme les autres. Seule la réponse à cet appel passe par le bus.
- L'extension écrit dans chaque canal ouvert un enregistrement de 32 octets par entrée physique ou par réarmement, suivi du nom du périphérique pour une entrée physique (format dans `org.neocompute.Shell1.xml`). Gio envoie avec `MSG_NOSIGNAL` : un canal fermé est une erreur, jamais un SIGPIPE qui tuerait le Shell (vérifié avec GJS 1.90.1, ainsi qu'un canal plein, qui refuse après 278 enregistrements).
- Le bout du serveur porte `SO_PASSCRED` : le noyau joint à chaque enregistrement le pid de son émetteur, et le serveur ne garde que ceux du pid du Shell (`GetConnectionUnixProcessID` du propriétaire vérifié). Un processus qui aurait obtenu une copie du bout de l'extension ne peut donc ni réarmer ni déclencher (test unitaire dans `channel.zig`).
- Un canal qui se ferme (extension désactivée, Shell arrêté) ou que l'extension ferme parce qu'il est plein désarme le serveur : il relâche et se met en pause, comme pour une extension perdue (P1), puis se réabonne. `NameOwnerChanged` reste en secours.
- Le contrôle `input-private` devient moniteur du bus pendant deux mouvements physiques : aucun message de `org.neocompute.Shell1` sauf des réponses, et le kill switch comme le canal du test entendent les deux. Mesuré dans la session `gnome` du lanceur (dbus-daemon 1.16.4) : le moniteur reçoit bien une copie du descripteur passé à `OpenInputChannel`. Un réarmement écrit à travers cette copie est écarté par la vérification du pid (1 sur 1). Sans `SO_PASSCRED`, tout processus capable de surveiller le bus aurait pu réarmer le serveur.

La sonde A24 (`input-probe`), `input-classify` et `kill-mouse` lisent ce canal au lieu du signal.

Huitième passe `selftest --real-session`, le 2026-11-29 à 13:19, après `neo-compute setup` (lancé par Arthur) et un redémarrage, l'extension 0.1.0+e4240927 chargée ; lancée par Claude sur la délégation d'Arthur, qui ne touchait ni la souris ni le clavier (binaire Debug, SHA-256 `4af5e7c98e993740...`) : `all subtests passed`, code 0, 30 contrôles `ok` et les 14 mêmes sautés.

- `input-private` : deux mouvements physiques entendus par le canal du kill switch et par celui du test ; un moniteur du bus de session (dbus-broker 37) n'a vu passer aucun message de `org.neocompute.Shell1`. dbus-broker remet lui aussi au moniteur une copie du descripteur, et le réarmement écrit à travers elle est écarté (1 sur 1).
- `input-classify` : aucun enregistrement physique pour 18 changements de périphérique injectés, 12 périphériques à nœud dans le seat, un geste simulé refusé.
- `kill-mouse` : 14 px logiques mettent en pause en 0,27 ms, 5 fois 3 px laissent le glisser aller au bout ; `kill-escape` : pause en 0,29 ms après 26 caractères ; `kill-pause` : le raccourci injecté par EI est ignoré, pressé sur le clavier uinput il réarme en 120,4 ms ; `indicator` `ok`.
- `release-*` : de 0,82 à 9,89 ms (budget 50 ms) ; `mouse`, `keyboard` et `type` `ok`.
## Mesures d'EP-025 (2026-11-29)

Mesures dans la session `gnome` du lanceur (gnome-shell 51.1 sans écran, écran virtuel 1920x1080 à l'échelle 1, GJS 1.90.1), binaire Debug, par `zig build session -- gnome exec -- zig-out/bin/neo-compute capture-probe` (US-095, `gnome/capture_probe.zig`).

### A25 : capture par l'extension

- GJS ne donne pas les pixels de Cogl à l'extension. Quand une fonction C remplit un tableau que JavaScript lui passe (`cogl_texture_get_data`, `clutter_stage_paint_to_buffer`), GJS lui donne une copie du `Uint8Array` (`gjs_byte_array_get_bytes` appelle `g_bytes_new`), libérée après l'appel. Mesuré : `get_data` annonce 8 294 400 octets écrits, le tableau reste intact. `Clutter.Stage.read_pixels` rend un tableau sans longueur, que GJS ne convertit pas.
- La seule voie vers des octets est `Shell.Screenshot.composite_to_stream`, celle de la touche de capture du Shell. Elle lit la texture dans une surface cairo, en fait un GdkPixbuf, encode ce pixbuf en PNG, et ne rend le pixbuf qu'après l'encodage. Ses octets bruts (`read_pixel_bytes`) partent ensuite dans le memfd du serveur.
- Écran 1920x1080, 20 captures : p50 344,6 ms, p95 361,5 ms côté serveur. Dans le Shell, rendu de la scène 1,0 ms au p95, `composite_to_stream` 356,6 ms (PNG de 1 465 Ko), écriture dans le memfd 1,5 ms. Le budget `screenshot` est de 30 ms au p95.
- Fenêtre de fixture 800x600 (`paint_to_content` de son acteur, rognée au cadre), 20 captures : p50 9,0 ms, p95 12,2 ms, au-dessus du budget `capture` de 8 ms.
- Fenêtre entièrement recouverte par le leurre plein écran : sa capture montre ses propres pixels (rouge de la fixture), l'écran au même point montre le leurre.
- Changement fait pendant la couverture : le client ne le dessine pas, ni à 1 s ni à 6 s (avant et après l'état `suspended` de 3,8 s). La capture rend la dernière image dessinée avant la couverture. Mutter n'envoie plus de rappel de trame à une surface cachée, et GTK 4 ne dessine qu'à ce rappel.
- Signal `damaged` de `Meta.WindowActor` : 0 en 5 s de fixture au repos, 300 en 5 s d'animation (une par trame à 60 Hz).
- **Verdict : A25 infirmée.** La capture de l'écran dépasse le budget de 30 ms au p95 d'un facteur 12, et aucune autre voie de GJS n'atteint les pixels sans encodage PNG. La fenêtre recouverte rend ses propres pixels, mais figés, et le signal de dommage existe.
- Conséquence prévue par le PRD (US-095) : US-096 passe `BLOCKED`, US-097 (ScreenCast par libpipewire) devient P0 et passe en livraison 1. ScreenCast fait redessiner un client recouvert (audit 4.1), ce que la capture par l'extension ne fait pas.

### US-097 : capture par ScreenCast et libpipewire

Session `gnome` du lanceur (échelle 1,5, écran virtuel 1920x1080), `zig build session -- gnome selftest`, machine au repos.

- `libpipewire-0.3.so.0` est chargée par `dlopen`, et ses types de fonctions viennent des en-têtes épinglés de PipeWire 1.6.12 (`build.zig.zon`, `protogen dlopen-types` limité au préfixe `pw_`). Un flux enregistre un moniteur (`RecordMonitor`, connecteur de `DisplayConfig`) ou une fenêtre (`RecordWindow`, `window-id` de Mutter), sans curseur. Il lit le nœud par son `object.serial` (`target.object`) et reçoit du BGRx en memfd : aucun modificateur n'est offert, donc pas de DMA-BUF.
- 20 `screenshot` passent par une seule session ScreenCast, ouverte jusqu'à sa première image en 42,2 ms. En ReleaseFast, `screenshot` met 7,5 ms au p50 et 8,2 ms au p95 sur 39 appels avec l'extension (budget de 30 ms), 41,4 ms pour le premier appel, et 7,9 ms au p95 sans l'extension. En Debug : 162,6 ms au p95, dont 0,23 ms de capture.
- Une fenêtre entièrement recouverte par le leurre plein écran rend ses propres pixels, alors que l'écran au même point montre le leurre. Un changement fait sous la couverture est dessiné par le client et arrive dans l'image 64 ms plus tard : ScreenCast fait redessiner une fenêtre recouverte, ce que la capture par l'extension ne faisait pas (A25).
- Le champ mot de passe de la fixture qui contient s3cret est noir dans l'image de sa fenêtre.
- Les premières images d'un flux de fenêtre peuvent être noires : sous une charge de 77, la texture de la fenêtre n'était pas encore peinte. Le backend attend une image non noire pendant 1 s au plus.
- Arrêt par l'indicateur (D11) : le crochet de test fait ce que fait son clic, `_stopSharing()`, qui arrête chaque handle autre qu'un enregistrement, sessions RemoteDesktop comprises (2 handles ici : le flux et le presse-papiers). Le `pw_stream` ne signale rien dans les 2 s, mais le signal `Closed` de la session ScreenCast arrive en 15 ms. Le serveur le lit avant chaque outil, se met en pause, relâche ce qui est tenu, et `left_click` comme `screenshot` répondent « Partage d'écran arrêté par l'utilisateur : en pause. Attends qu'Arthur réarme. ». Après le réarmement, une nouvelle session capture.
- Sans l'extension, `screenshot` passe par ce repli, et la table de capacités l'indique. Sans libpipewire (nom de bibliothèque absent), `screen_capture` est absente et `screenshot` répond le message du PRD.

### A40 : presse-papiers de la session RemoteDesktop

Contrôle `clipboard` du selftest, avec la fixture GTK 4 `--role clip`.

- `EnableClipboard` émet aussitôt un `SelectionOwnerChanged` pour le propriétaire courant. Une copie de la fixture est signalée 2,2 ms plus tard, et `SelectionRead` en rend le texte en 0,8 ms.
- Mutter 51 enveloppe `mime-types` dans un tuple `(as)` pour la session RemoteDesktop (`pack_mime_types`), alors que son interface `Clipboard` envoie `as`. Le backend lit les deux formes.
- `SetSelection` puis `SelectionTransfer`, `SelectionWrite` et `SelectionWriteDone` : la fixture colle le texte que le serveur a écrit (2 transferts servis). Mutter refuse de lire la sélection propre d'une session (« Tried to read own selection ») : le serveur rend alors le texte qu'il a écrit.
- Une copie qui porte `x-kde-passwordManagerHint` est refusée par le message de FR-26, sans son texte. Mutter ne donne pas le pid du propriétaire, d'où « une application inconnue » dans ce message, et une application `deny` n'est pas reconnue à son pid.
- 9 000 chiffres sont tronqués selon FR-16 (« … 1040 caractères omis »).
- Propriétaire arrêté par SIGSTOP : la réponse « Presse-papiers illisible : l'application propriétaire ne répond pas. » arrive en 200,8 ms. Une fois le propriétaire reparti, la lecture suivante rend son texte.
- **Verdict : A40 validée.** Le repli par l'extension (`St.Clipboard`, `owner-changed` de `Meta.Selection`) n'est pas construit.

### US-096 : capture GNOME complète par ScreenCast

Session `gnome` du lanceur, `zig build session -- gnome selftest`, binaire Debug, machine au repos. Décision d'Arthur du 2026-11-29 (« Amendement du 2026-11-29 »).

- Oracle (`capture-oracle`) : aux échelles 1, 2 et 1,5, l'image brute du flux de l'écran et celle que le Shell rend de sa scène (`CaptureScreen`, par memfd) ont la même taille, et 0,000 % des pixels diffèrent de plus de 8 sur un canal.
- Géométrie (`capture-window`, `capture-scale`) : les six repères de la fixture `marks` sont à 1 px au plus de leur rectangle, dans l'image de l'écran comme dans celle de la fenêtre, aux échelles 1, 2 et 1,5. L'image brute de l'écran mesure 1920 px de large, soit 1920 x 1, 960 x 2 et 1280 x 1,5 ; celle de la fenêtre 560, 1120 et 840 px pour un cadre de 560 px logiques.
- Flux d'une fenêtre : Mutter le dimensionne pour la plus grande taille que la fenêtre peut prendre (1920x1080 ici), écrit l'image de la fenêtre dans son coin en haut à gauche et des zéros au-delà, alpha compris. `SPA_META_VideoCrop` donne la taille de la texture, ombres du client comprises. Une fenêtre faite d'une seule surface est copiée telle quelle ; toute autre est repeinte hors écran à l'échelle de ressource de son acteur, l'échelle de l'écran arrondie au-dessus (2 pour 1,5), alors que le crop garde la taille de la texture (`meta_window_actor_paint_to_bitmap`, Mutter 51.1). Mesuré à 1,5 : crop de 882x494 pour un tampon de 588x329 logiques, image à l'échelle 2. Le backend lit l'échelle à l'étendue de l'image, sur la ligne qui passe par le milieu du cadre.
- Dommages (`capture-damage`) : Mutter 51.1 joint `SPA_META_VideoDamage` à chaque image d'un flux d'écran (46 sur 46), mais toujours l'écran entier, au repos comme après un changement. La source le dit : le flux cumule ses dommages dans un observateur `BEFORE_PAINT`, que la scène appelle sans zone à redessiner, d'où l'écran entier (`meta_stage_before_paint`, `meta_stream_source_accumulate_damage`). Les régions de ces images viennent donc des tuiles de 64 px qui diffèrent de l'image précédente, hachées en entier (toutes les lignes) dans le fil de PipeWire par `neo_pixel_hash` : 45 images sur 46 réduites ainsi, la première ne sert que de référence. Un changement de couleur du nuancier donne 6 régions dans 640,384,640,384, soit 11 % de l'écran, qui touchent le nuancier, et le compteur de sa fenêtre avance.
- Stabilisation : sans flux, une action pendant l'animation se stabilise en 50 ms, car AT-SPI ne signale rien. Sous un flux, elle reste occupée jusqu'à la relecture de l'arbre du cœur, deux lectures identiques à 250 ms d'intervalle (509 ms), comme sous Windows. Une fois l'animation arrêtée, elle se stabilise en 64 ms. Une animation qui alterne deux teintes se replie sur un flux qui enregistre une image sur deux : la fixture parcourt donc 8 teintes.
- `ui-marks` : 44 éléments sur 44 marqués sur l'image de la fenêtre. En Debug, `ui_tree marks` met 174,4 ms au p95 et dépasse de 85,9 ms `screenshot` (79,9 ms) plus `ui_tree` (8,6 ms) : le dessin des repères est du code du cœur compilé en Debug. Le budget se mesure en ReleaseFast (ci-dessous).
- Masque : le champ mot de passe qui contient s3cret est noir dans un `zoom` de 881x72 sur lui et 12 px autour, et la marge ne l'est pas (`password-mask-image`). Fenêtre minimisée : « Fenêtre minimisée : restaure-la avec window_set (state normal) avant la capture. », sans image, texte existant du cœur (`capture-minimized`). Client arrêté par SIGSTOP : l'image est refusée par le message de FR-42 (`capture-scan-refused`).
- Indicateur (`capture-indicator`) : allumé pendant le flux d'un serveur neuf (2 handles, 1 avant), son handle disparu une fois le serveur arrêté.
- Libellé (`capture-label`) : présent dans le flux, en action (80,8 % des canaux de son rectangle changent) comme en pause (71,7 %). Placé à `m.y + 8`, il descendait jusqu'à y = 35 et entrait de 3 px dans la zone de travail (y = 32) : il est maintenant centré dans la barre du haut (823,2,273,27), et le contrôle `indicator` de US-094 reste `ok` (un clic sur son centre atteint le canevas plein écran dessous).
- Un changement d'échelle ferme les flux d'écran de Mutter (mesuré : la capture suivante répondait l'arrêt par l'utilisateur). Un `Closed` à moins de 3 s d'un `MonitorsChanged` rouvre le flux sans pause.
- Budgets en ReleaseFast : serveur `zig build -Doptimize=ReleaseFast`, son `setup` et un nouveau Shell dans une session `gnome`, fixture GTK au premier plan, 40 appels de chaque après un premier, deux séries. `ui_tree marks` de la fenêtre met 13,8 ms au p95, moins que `screenshot` de la fenêtre (10,1 et 9,6 ms) plus `ui_tree` (6,2 et 6,3 ms) : 2,5 et 2,2 ms en deçà, budget de 8 ms au-delà. `screenshot` de l'écran 1920x1080 met 11,9 et 12,4 ms au p95 (budget de 30 ms), contre 8,2 ms pour US-097 sans fixture ouverte ni hachage des tuiles.

## Mesures d'EP-026 (2026-11-29)

Session `gnome` du lanceur (gnome-shell 51.1 sans écran, écran virtuel 1920x1080 à l'échelle 1), `zig build session -- gnome selftest --background` en Debug, puis le même selftest d'un serveur ReleaseFast (`zig build -Doptimize=ReleaseFast --prefix <dossier>`, lancé par `zig build session -- gnome exec -- <dossier>/bin/neo-compute selftest --background`, qui fait son `setup` et redémarre le Shell). Code : `gnome/selftest_background.zig`, `gnome/foreground.zig`.

### Leurre, utilisateur et témoin (US-100)

- Le leurre est `gtk_fixture.py --role decoy --fullscreen --animate`, un autre processus que la fixture recouverte ; sa bande animée se redessine à chaque image. L'utilisateur est une session RemoteDesktop du selftest, distincte de celle du serveur, qui presse F15 toutes les 250 ms (4 F15 par seconde lus par le leurre).
- Le témoin a sa propre connexion au bus et appelle `Witness` de `org.neocompute.Shell1.Test` toutes les 50 ms (50,1 ms mesurées) : fenêtre active, pointeur, nombre de changements de propriétaire du presse-papiers (`owner-changed` de `Meta.Selection`) et nombre de passages du dernier périphérique de Mutter à un périphérique virtuel autre que celui de l'utilisateur, nommé par `WitnessMark` (classement de US-083). Une touche du leurre autre que F15 est aussi une violation.
- `bg-must-catch` : un clic d'une seconde session EI est vu (pointeur déplacé, un passage à « Virtual pointer device for seat »), avec l'échantillon avant et après.
- `bg-loop` : 1 000 actions, `set_value` du champ et du curseur et `select` d'une ligne de liste, chacune lue dans le journal de la fixture (334 textes, 333 valeurs, 333 lignes), 0 violation, 0 session d'entrée ouverte par le serveur. GTK 4 retarde le clic d'un bouton de 250 ms et perd une activation qui arrive avant (`gtk_real_button_activate`) : `invoke` sur un bouton ne donne pas un effet par action à ce rythme, la boucle ne l'emploie donc pas (15 activations sur 334 au premier essai).

### Garde du premier plan (US-101)

- Une fenêtre que la fixture recouverte ouvre sans jeton d'activation s'affiche sans prendre le focus : la prévention du vol de focus de Mutter suffit. La garde est prouvée par une prise de focus simulée (`SimulateGesture`, `key`) : renvoyée au leurre par `Main.activateWindow` 10 fois sur 10, exposée 0,9 ms au p50 et 2,4 ms au pire (budget de 200 ms). Le délai court de la notification au fil du kill switch par le canal privé jusqu'au retour de `Activate`.
- Règle du geste : l'extension lit l'événement Clutter en cours au moment de `notify::focus-window`, et hors événement le jeton d'activation qui a donné le focus (amendement « origine d'un changement de focus », qui porte l'exposition à 21 ms par l'attente de 20 ms). Un clic, Alt ou Super d'un périphérique à nœud est un geste ; les gestes simulés `click`, `alt` et `super` ne sont pas restaurés, le résultat le dit et l'audit porte `"guard":"user"`.
- `guard_late` : une prise de focus 300 ms après le retour de l'action est rendue en 1,1 ms ; l'appel suivant porte « Premier plan pris par ... après l'action précédente » et l'audit `"guard_late":"restored"`.
- `app_launch` : la nouvelle fenêtre prend le focus 21 fois sur 21 (audit 4.1 confirmé), rendu chaque fois en 2 ms au plus. `window_set` `state: normal` restaure 20 fois sur 20 sans changer le focus.

### Cible, recouvrement, stabilisation (US-102)

- `{occluded}` sous le leurre, absent leurre minimisé et avec une bande de 16 px visible, présent sous une couverture plus grande. Une action sans effet AT-SPI sous le leurre animé se stabilise en 50 ms au p95 (budget de 150 ms) : la stabilisation lit le compteur AT-SPI, jamais l'écran. Une cible fermée pendant l'action : l'appel suivant répond « Fenêtre cible fermée : rappelle window_list », le suivant n'a plus de cible.

### Capture recouverte et état suspendu (US-103)

- Mutter accepte une fenêtre de 2560x1440 sur l'écran de 1920x1080 quand son contenu demande cette taille (`--min-size`, `set_size_request`) ; une taille par défaut seule est ramenée à l'écran, et `auto-maximize` maximise une fenêtre presque aussi grande que lui.
- `suspend_state` de `Meta.Window` n'est pas dans la typelib mais se lit en JavaScript ; une fenêtre recouverte passe à 3 (`suspended`) en 3,1 à 3,4 s, et son client ne dessine plus (aucun `drawn` en 600 ms après un changement de couleur). Un flux ScreenCast de la fenêtre fait redessiner son client, alors que Mutter rapporte toujours 3 : le backend ne déclare donc `suspended` qu'une fenêtre qu'aucun flux n'enregistre, et l'image porte « Fenêtre recouverte : le compositeur a suspendu son application, l'image peut être figée. Rappelle screenshot dans un instant : la capture la fait redessiner. » Texte distinct de `frozen_image`, qui nomme Chromium et conseille une bande de 16 px.
- La première image d'une fenêtre suspendue montrait l'ancienne couleur dans une passe ReleaseFast sur quatre, déjà la nouvelle dans les autres et en Debug : le flux réveille le client, parfois avant sa première image. La ligne reste donc une précaution, et l'image suivante, sans elle, est toujours à jour. Le changement de couleur part 500 ms après l'état 3 : envoyé aussitôt, le client l'a dessiné une fois, avant d'avoir appliqué l'état. `screenshot` de la fenêtre de 2560x1440 recouverte : 15,2 ms au p50 et 16,2 ms au p95 en ReleaseFast (budget `bg-capture` de 60 ms), 299 ms au p95 en Debug (réduction et JPEG du cœur en Debug).

### Raccourci et libellé (US-104)

- Mutter répète un raccourci tenu, même d'un clavier EI : 34 activations en 1,5 s, chacune marquée `FLAG_REPEATED`. L'extension les écarte et les compte (`RearmRepeats`) : une seule bascule, en 0,2 ms après la touche (budget de 100 ms) ; un second appui réarme en 0,3 ms. Le raccourci d'un clavier injecté ne bascule rien.
- En mode arrière-plan, un mouvement physique de 40 px, une touche physique simulée et un Échap réel ne mettent pas en pause ; Échap arrive au leurre. Le libellé seul lit « neo-compute is acting in the background: Ctrl+Alt+Shift+N pauses », affiché et non réactif.

## Mesures d'EP-027 (2026-11-30)

Session `kde` du lanceur : un KWin hôte (`kwin_wayland --virtual`, 1280x800, socket `wayland-host`, bus à part donné aux commandes par `NC_HOST_BUS`) et, plein écran dans cet hôte, le KWin 6.8.3 essayé (`--wayland-display wayland-host --socket wayland-nc`, 1280x800 à l'échelle 1). Code : `src/backend/linux/kde/`, `tools/linux-session/session.zig`.

### Écart : Plasma imbriqué au lieu de la vraie session (US-105)

- Réponse d'Arthur, 2026-11-30 : « Ok vas-y ». La sonde de US-105 et les contrôles de EP-027 tournent dans le Plasma imbriqué de la session `kde`, pas dans sa vraie session Plasma, et ses gestes physiques sont simulés sans toucher à sa session GNOME.
- Ce qui rend la simulation physique : un contexte EIS du KWin hôte (`physical.Hand.open`) déplace le pointeur et presse des touches de l'hôte, que le KWin essayé reçoit par sa fenêtre comme une entrée de son propre siège Wayland, jamais comme un contexte EIS à lui. Pour lui, c'est un geste physique. Un second contexte EIS du KWin essayé (`Hand.openSession`) joue l'autre injecteur.
- La sonde (`neo-compute kde-probe [SECONDES]`) refuse de tourner hors d'un tel banc sans `--real-session`.
- Réponse d'Arthur, 2026-11-30, à la revue d'EP-027 : « Si tout a été prouvé dans le plasma imbriqué on peut considérer que c'est ok ». La passe du banc tient lieu de celle de la vraie session pour US-105 ; `--real-session` reste disponible.

### A27, A28, A41 : verdicts de la sonde (US-105)

Passe de 60 s, sans aucun dialogue :

- EIS : `connectToEIS` ouvre un contexte, fermé sans événement.
- Capture : `CaptureWindow` d'une fenêtre de la sonde, 1000x808 (son `frameGeometry`), en 37,9 ms.
- Script : un script qui liste les fenêtres, chargé puis déchargé ; raccourci de pause déclaré puis retiré.
- Pointeur : `workspace.cursorPos` lu, `cursorPosChanged` reçu pendant un mouvement de la main hôte.
- **A27 validée dans le banc** (EIS, ScreenShot2 et Scripting sans dialogue pour un processus sans fichier `.desktop`) ; **A28 validée**.
- Soustraction : 200 positions absolues injectées par un second contexte EIS dans une fenêtre de la sonde, 40 mouvements de plus de 8 px de la main hôte. 40 sur 40 détectés, en 1,00 ms au p50 et 11,86 ms au pire (seuil de 100 ms), 0 injection prise pour un mouvement physique. **A41 validée dans le banc**, avec une réserve de la revue du 2026-11-30 : sur quatre passes de la revue, une a manqué un mouvement de la main hôte sur 40 (39 détectés, 0 injection prise pour physique), les trois autres 40 sur 40, soit 1 manqué sur 160. La cause n'est pas établie (la sonde nomme désormais, pour chaque mouvement manqué, l'injection la plus proche dans le temps et sa distance). Le critère de A41 demande chaque mouvement : la passe sur la vraie session tranchera. Règle retenue (`kde/subtract.zig`) : un curseur à plus de 8 px de chaque position injectée dans les 250 dernières ms, et de la dernière, vient d'un autre.

### `QueryPointer` (US-106)

- Mesuré sur KWin 6.8.3 : `org.freedesktop.a11y.Manager.QueryPointer` ne rend qu'une position relative à la fenêtre sous le pointeur et le pid de cette fenêtre ; au-dessus du bureau, il répond l'erreur `UnknownToplevel` « No window ». Il ne donne donc pas de position d'écran.
- Écart avec US-106 (« sinon de QueryPointer ») : sans le script, `cursor_position` est absent avec cette raison dans le tableau des capacités. La sonde garde l'appel pour le mesurer.

### Script persistant (US-106) et A44

- Fichier `kwin-<pid>.js` en mode 0600, `Next` et `Event` refusés (`AccessDenied`) à tout autre nom que celui de KWin. Un second canal du même processus prend `neo-compute-<pid>-<n>`.
- `window_list` : 0,18 ms au p95 en ReleaseFast (budget de 5 ms). `window_set` : 2,36 ms au p95 en ReleaseFast (budget de 20 ms) ; déplacer, redimensionner, minimiser, restaurer, monter et maximiser laissent le leurre actif 30 fois sur 30.
- **A44 validée** : serveur tué par SIGKILL, le script se décharge en 2,8 à 3,1 s (`isScriptLoaded` à `false`, tolérance de 5 s).

### Entrée et kill switch (US-107)

- `type-unicode` : « é ü 😀 中文 » 5 fois et « aé b😀c中文d » insérés exactement, les caractères hors disposition par l'interface de texte EI, dans l'ordre avec les touches. **A34 validée.**
- Relâchement : Maj tenue relâchée en 7,5 à 8 ms après la fin de stdin, SIGINT et SIGTERM ; une touche ordinaire tenue relâchée en 0,96 ms après SIGKILL.
- **Défaut de KWin 6.8.3, réel** : quand le nom de bus de l'appelant d'un contexte EIS disparaît pendant qu'il tient un modificateur, KWin plante (`~DbusEisContext` → `releasePressedAndTouches` → `eis_device_keyboard_send_xkb_modifiers`, SIGSEGV, trace prise sous gdb). Un serveur tué par SIGKILL pendant `hold_key shift` fermait donc la session Plasma de l'utilisateur. Deux contournements ont échoué : placer le descripteur du bus au-dessus de celui d'EIS, et un processus qui tient le nom de bus 300 ms (fermer le descripteur EIS ne relâche pas les touches). Corrigé par le gardien de relâche EI (amendement ci-dessous).
- Kill switch : un déplacement de 7 px pendant `left_click_drag` ne déclenche rien 5 fois sur 5, un de 9 px met en pause 5 fois sur 5 (0,28 ms au pire). Le raccourci déclaré par le script, pressé par le second contexte, met en pause en 40 ms au pire (budget de 100 ms) ; `key` et `hold_key` de sa combinaison sont refusés. Revue du 2026-11-30 : le refus comparait la combinaison telle qu'écrite, et `key ctrl+alt+shift+R` ou `ctrl+alt+R` pressaient les touches du raccourci sans être refusés. Il compare désormais les touches résolues sur la disposition active (`Input.reserved`), et le contrôle `key-reserved` essaie ces graphies.
- Dialogue système : la fenêtre active d'`app` `org.kde.polkit-kde-authentication-agent-1` fait refuser l'entrée avec le texte de US-119. Écran verrouillé (`ActiveChanged` du nom de KWin) : entrée et `screenshot` refusés.
- **Défaut de KWin 6.8.3, propre au banc** : le backend Wayland imbriqué plante (`WaylandEglCursorLayer::endFrame` → `Pointer::setCursor` sur un `wl_pointer` détruit) quand le siège de l'hôte perd son dernier pointeur. Contournement : `physical.Hand` garde ouvert, pour la vie du processus, un contexte EIS d'ancrage de l'hôte.

### Capture, presse-papiers et libellé (US-108)

- `screenshot` par `CaptureScreen`, fenêtre par `CaptureWindow` rognée au `frameGeometry` : chaque repère de la fixture à 0 px de son rectangle à l'écran, dans la fenêtre en vue, recouverte par le leurre plein écran et minimisée. ReleaseFast : `screenshot` 10,9 ms au p95 (budget de 30 ms), fenêtre recouverte 3,9 ms au p95 (budget de 60 ms) ; Debug 107 et 25 ms (réduction et JPEG du cœur). Fenêtre fermée : « Fenêtre fermée : rappelle window_list ».
- Presse-papiers par `ext-data-control-v1`, sans focus : texte copié par la fixture lu, copie marquée `x-kde-passwordManagerHint` refusée sans lecture, texte posé par le serveur collé par la fixture. Le fil Wayland enregistre désormais les objets créés par le compositeur (identifiants à partir de `0xff000000`, `data_offer`).
- Libellé : surface `zwlr_layer_shell_v1` de la couche overlay, en haut au centre, dessinée par le serveur en `wl_shm` avec une police bitmap d'Adwaita Mono (OFL 1.1, `tools/labelfont/gen.py`), région d'entrée vide. Contrôle `indicator` : libellé « en action » 274x29 vu dans la composition de KWin, un clic sur son centre atteint le canevas plein écran dessous, effacé 1,5 s après l'action, libellé « en pause » 360x29 pendant la pause. Absent du `screenshot` du serveur pris au même moment : **A43 validée** (`hide-caller-windows`).
- Mots de passe (revue du 2026-11-30) : sous KDE, la fenêtre se relie à son arbre AT-SPI par pid et titre. Contrôle `password-mask-image` : le champ mot de passe de la fixture GTK, rempli de `s3cret`, est noir dans `screenshot` de sa fenêtre recouverte par le leurre, et la rangée au-dessus ne l'est pas.

### Mode arrière-plan (US-109)

- Leurre plein écran animé d'un autre processus ; l'utilisateur est un second contexte EIS du KWin essayé qui presse F15 toutes les 250 ms. Le témoin lit toutes les 50 ms (50,1 ms mesurées), par un script KWin du selftest distinct de celui du serveur, la fenêtre active et le curseur, et par `ext-data-control` les changements de propriétaire du presse-papiers. `bg-must-catch` : un clic d'un troisième contexte est vu (curseur déplacé). `bg-loop` : 1 000 actions sur la fixture recouverte, chaque effet lu dans son journal, 0 violation, 0 session d'entrée du serveur.
- Garde : la fixture activée par un script pendant l'action, sans geste, est rendue au leurre par le script du serveur 10 fois sur 10, exposée 1,0 ms au p50 et 1,7 ms au pire (budget de 200 ms). `window_set` `state: normal` restaure 40 fois sur 40 sans changer la fenêtre active ; `app_launch` : la nouvelle fenêtre prend le focus 21 fois sur 21, rendue en 1,4 ms au pire.
- Règle du geste sous KDE : KWin ne donne à un script ni clic ni touche. Est un geste un raccourci global pressé (`globalShortcutPressed` de kglobalaccel, émis par le nom de KWin : Alt+Tab, tout accord avec Meta) ou un curseur déplacé par un autre que le serveur dans la seconde avant l'activation, posé sur la fenêtre activée. Contrôle `bg-guard-user` : pointeur amené sur la fixture, Alt+Tab et Meta+` le pointeur hors de la fixture, chaque fois non restauré, avec `"guard":"user"` dans l'audit.
- Écart avec la règle de US-101 : un clic sur une fenêtre sans mouvement du pointeur dans la seconde qui précède n'est pas vu comme un geste, et Meta seul (lanceur de Plasma, par `ModifierOnlyShortcuts`) ne passe pas par kglobalaccel. La garde ne limite pas pour autant l'utilisateur : elle n'agit que sur une fenêtre de la cible de l'agent, pendant l'action et les 2 s qui suivent, trois fois au plus.
- A31 sous KDE : mesurée par `occlusion-probe linux` dans la session `kde`, voir « A31 : Chromium recouvert » dans les mesures d'EP-029.

## Amendement du 2026-11-30 : gardien de relâche EI sous KDE (US-107)

- Réponse d'Arthur, 2026-11-30 : « Ok vas-y », sur la recommandation d'un gardien intermédiaire plutôt que d'accepter le critère tel quel.
- Sous KDE, `main` crée par `fork` un gardien au démarrage, comme le lanceur : avant tout fil et avant le filtre de P9, sans `exec`. Il appelle `setsid`, ne garde que son socket de contrôle et ignore SIGINT, SIGHUP, SIGTERM et SIGPIPE : un signal au groupe du serveur ne l'atteint pas. P10 nomme désormais `kde/eis_guard.zig` parmi les sites qui créent un processus (`tests/spawn_sites_test.zig`).
- Pour chaque session d'entrée, le serveur lui demande un flux sur le socket de contrôle. Le gardien appelle `connectToEIS` sur sa propre connexion au bus, remet au serveur un bout d'une paire de sockets et relaie le flux EI entre ce bout et celui de KWin, message entier par message entier. Il lit chaque message au passage, avec les tables générées d'EI : objets et interfaces, dernier numéro de série, touches et boutons tenus. Un intermédiaire plutôt qu'un descripteur partagé : son état est toujours exact, et un message que le serveur laisse à moitié écrit à sa mort n'est jamais transmis.
- À la fermeture du bout du serveur (fin de session, sortie, plantage, SIGKILL), il transmet ce que le serveur a écrit en entier, relâche ce qui reste tenu, envoie la trame, attend la réponse de KWin à un `sync` (200 ms au plus) et se déconnecte en EI. Aucun modificateur n'est tenu quand KWin détruit le contexte. Une fois le socket de contrôle fermé et ses relais finis, il sort.
- Revue du 2026-11-30 : un message de KWin reçu au moment où le bout du serveur se fermait faisait abandonner le relais sans relâcher ce qui était tenu, d'où le plantage que le gardien doit empêcher. Le relais relâche désormais aussi dans ce cas (test « a server gone as KWin writes to it »).
- Mesuré dans la session `kde` : Maj tenue par `hold_key`, serveur tué par SIGKILL, Maj relâchée en 0,98 ms, KWin vivant après (même pid, script qui répond) ; contrôle `release-sigkill-modifier`. Le lanceur et le gardien ont disparu 500 ms après le SIGKILL du serveur.
- Sans gardien (création échouée), l'entrée KDE est refusée avec sa raison plutôt que d'exposer la session au plantage. Un gardien tué lui-même par SIGKILL pendant qu'un modificateur est tenu reproduirait le défaut : c'est le risque qui reste, et il ne vient plus du serveur.


## Amendement du 2026-11-30 : source physique exacte sous KDE

- Constat de la revue d'EP-027 : sous KDE, le serveur devine l'origine d'un geste. La soustraction (P2) a manqué un mouvement physique sur 200 dans le banc, et la règle du geste ne voit pas un clic sans mouvement dans la seconde qui précède (écart avec US-101, mesures d'EP-027). Le raccourci de pause, pressé par n'importe quel contexte EIS de la session, lève aussi la pause : FR-12 n'y est tenu que contre le serveur lui-même.
- Options pesées : lire evdev (souris et pavés tactiles seulement, D4, lecteur de US-121) ; un plugin KWin en C++ qui filtre l'entrée avec l'identité du périphérique (exact, clavier compris, mais lié à l'ABI interne de chaque version de KWin et exécuté dans le compositeur) ; garder la soustraction et amender les critères.
- Réponse d'Arthur, 2026-11-30 : « Ok vas-y », sur la recommandation : evdev, prouvé dans un banc VM d'une session Plasma complète dont l'entrée QEMU est physique pour l'invité, tout en local et sans coût. Sous KDE, `--physical-input evdev` devient la source exacte du kill switch, de la garde et du réarmement (clic physique sur le libellé, comme sous wlroots) ; sans l'option, la soustraction reste le repli, nommé approximatif. US-129 et US-130 ; US-107 et US-109 se certifient avec US-130.
- Second temps, même jour. Le réarmement par raccourci ne peut pas être sûr sous KDE : KWin ne dit pas de quel périphérique vient une touche, et lire les claviers par evdev donnerait toutes les frappes (D4). Recommandation : evdev comme seule racine de confiance sous KDE comme sous wlroots ; la pause ne se lève que par un clic physique sur le libellé, prouvé par l'appariement de l'appui et du relâchement de `wl_pointer.button` avec ceux d'evdev à 1 ms près (A48), plutôt que par la fenêtre de 50 ms de US-125, qu'un clic injecté pendant un clic physique ailleurs passerait ; sans evdev, pas d'entrée réelle sous KDE. Réponse d'Arthur : « Ok vas-y je suis ta recommandation ». P2 est réécrit sur le modèle de P3, US-130 réécrite ; la soustraction ne sert plus qu'à la mesure.
- Banc VM : image Fedora KDE Plasma épinglée par SHA-256, installée sans intervention hors du dépôt, VM sans interface réseau, commandes par vsock. Le téléchargement de l'image est la seule étape réseau, celle de l'outillage du banc ; le serveur n'ouvre toujours aucune connexion.

## Mesures de US-129 et US-130 (2026-11-30)

Banc `kde-vm` sur la machine d'Arthur (QEMU 11.1.3, KVM, Fedora 45), image de base `kde-aa3a72ce921409ab.qcow2` (Plasma Login Manager, KWin 6.8.1 de l'image Live, noyau 7.2.11), serveur Debug. Le Plasma imbriqué du banc `kde` reste celui de l'hôte (KWin 6.8.3).

### Banc VM (US-129)

- Image : l'image Live Fedora KDE Plasma 45 (`Fedora-KDE-Desktop-Live-45-1.4.x86_64.iso`), épinglée par le SHA-256 du fichier CHECKSUM de Fedora, dont la signature par la clé Fedora 45 a été vérifiée à l'épinglage. Écart avec le kickstart du critère : Anaconda ne s'installe pas sans écran depuis une image Live, donc une VM de construction (Fedora Cloud Base 45, épinglée de même), sans réseau, copie le système de l'image Live sur le disque de base, le configure pour le banc (`vm/install.sh` par cloud-init, sans intervention) et écrit son noyau et un initramfs pour disque, que les VM des contrôles démarrent directement. Aucun paquet ne vient du réseau : un paquet du banc absent de l'image Live fait échouer la construction en le nommant. Le téléchargement des deux images est la seule étape réseau ; les VM n'ont aucune interface (`-nic none`) et le serveur n'ouvre toujours aucune connexion.
- Session Plasma prête (KWin, plasmashell et l'agent répondent) en 10,9 à 11,1 s sur l'image finale, sous le budget de 60 s. L'image Live ouvre au premier login le centre de bienvenue, qui prenait le premier plan (`bg-loop`) et passait pour un dialogue (`kde-probe`) : `plasma-welcome` et `plasma-discover-notifier` sont retirés de l'image. Fedora 45 remplace SDDM par Plasma Login Manager, configuré par `/etc/plasmalogin.conf` (`[Autologin]`, source : dépôt `plasma-login-manager` via Context7). Les étiquettes SELinux sont écrites hors ligne, validées contre la politique binaire de l'image.
- QMP `input-send-event` adresse la console (`video0`), à laquelle les périphériques virtio sont liés par `display=video0` ; adresser le périphérique d'entrée échoue (« not bound to a QemuConsole »). Sans `i8042=off` et `vmport=off`, l'invité a deux souris PS/2 de plus.
- Le noyau ne transmet pas un événement absolu dont la valeur n'a pas changé : une tablette renvoyée au même point ne bouge pas le pointeur, que l'entrée injectée a pu déplacer entre-temps. La main du banc passe par un point voisin.
- Le témoin a relevé que QEMU et virtiofsd héritaient du `HOME` réel : ils reçoivent maintenant un environnement réduit à `PATH`, et le dossier de la course comme `HOME`. Un lanceur mort emporte sa VM (`-run-with exit-with-parent=on`) ; le suivant retire son dossier et son overlay.

### A42 sous KWin : validée (US-130)

- Contrôle `virtual-no-evdev` : un contexte EIS ouvert et 200 mouvements injectés laissent `/dev/input` inchangé (`by-path event0 event1 event2 event3 event4 mice mouse0 mouse1`) et n'ajoutent aucun événement aux deux pointeurs lisibles.
- `kde-probe` : 200 injections par EIS et 40 gestes de la tablette QEMU ; les 40 lus par evdev (p50 0,82 ms, max 2,05 ms), aucun événement evdev sans geste.
- La règle udev du `README` ouvre la tablette et la souris virtio et laisse le clavier virtio illisible ; le lecteur le refuserait de toute façon (touches de lettres dans `EVIOCGBIT`). Descriptions et événements enregistrés dans `tests/linux/golden/evdev/vm.json`.

### A48 : validée (US-130)

- Sur 7 clics QEMU sur le libellé, KWin date chaque `wl_pointer.button` à la milliseconde exacte de l'événement evdev du même front (écart nul en millisecondes ; 800 µs et 548 µs de la troncature dans le dernier passage). La tolérance de 1 ms tient.
- Un clic EIS sur le libellé à 38,8 ms d'un appui QEMU ailleurs est refusé : la fenêtre de 50 ms de US-125 l'aurait accepté. Le refus compte dans `rearm_refused` de la ligne d'audit suivante.
- KWin déplace le focus du pointeur un moment après un mouvement absolu EIS : un appui 5 ms après est allé à la fenêtre dessous, 25 ms après il atteint le libellé. Un geste QEMU arrive après un geste EIS envoyé plus tard que lui (virtio, evdev, libinput).

### Kill switch, garde et pause sous evdev (US-130)

- `kill-mouse` : 7 unités de la souris QEMU pendant `left_click_drag` laissent l'action 5 fois sur 5, 9 unités la mettent en pause 5 fois sur 5 (max 0,99 ms) ; un bouton physique pendant `hold_key` la met en pause 5 fois sur 5 (max 1,64 ms). Les unités d'une souris relative sont comptées comme des pixels ; une tablette ou un pavé est ramené aux pixels logiques de l'écran.
- `kill-pause` : le raccourci d'un second contexte EIS met en pause 5 fois sur 5 (max 40,59 ms) et ne la lève plus ; seul le clic QEMU sur le libellé la lève.
- `bg-guard-user` : un clic QEMU sans mouvement dans la seconde qui précède, puis l'activation de la fixture, laissé 10 fois sur 10 avec `"guard":"user"`. `bg-guard-restore` : une activation sans geste rendue 10 fois sur 10 (pire 13,36 ms).
- En mode arrière-plan, le raccourci continue de basculer la pause (FR-36 : les gestes de l'utilisateur n'y mettent rien en pause) et le libellé ne prend pas de clic.
- A41 en session complète, mesurée seulement : 40 mouvements sur 40 détectés par soustraction (p50 0,95 ms, max 13,92 ms), aucune injection prise pour physique.

### Verrouillage pendant une action (FR-59)

- Défaut trouvé dans `kde-vm` : le kill switch, sous KDE comme sous GNOME, mettait `Control.cancel` quand l'écran se verrouillait pendant une action. Le dispatcher prenait la requête pour une annulation du client et n'y répondait pas : le client attendait une réponse qui ne venait jamais. `Control.interrupt` arrête l'action et la fait répondre par le texte du verrou, sans pause. Le contrôle `locked` verrouille pendant un `hold_key` : réponse 3,1 ms après `Lock`, serveur non en pause ; le selftest GNOME passe avec le même changement.

### A27 en session complète : validée

- `kde-probe` dans `kde-vm` : EIS, ScreenShot2, script, pointeur et raccourci sans aucun dialogue. Les seules surfaces nouvelles pendant les étapes sont le bureau (type 1) et le panneau (type 2) de plasmashell, posés après le démarrage ; la sonde distingue désormais une fenêtre qui demande (normale, dialogue, utilitaire) d'une surface du shell.

### Saisie hors disposition sous KWin

- En session complète, une espace tapée par le clavier EI entre deux textes de l'interface texte EI est arrivée après le second (`"é ü 😀中文 "`). Un aller-retour EI avant la touche ne suffit pas : GTK applique un commit à sa réception et met une touche en file. Un texte qui contient un caractère hors disposition passe donc entier par l'interface texte, Retour et Tab compris, comme texte : un champ d'une ligne peut les perdre, comme sous GNOME, et `key Return` envoie toujours la touche.

## Mesures d'EP-029 (2026-11-30)

### A46 : accessibilité de Chromium et Electron au lancement (US-113)

- A46 validée. Le lanceur reconnaît un programme Chromium ou Electron à `resources.pak` ou `chrome_100_percent.pak` dans le dossier de son chemin réel : le script `google-chrome-stable` mène à `/opt/google/chrome`, `helium` à `/opt/helium`, et `/usr/share/cursor/cursor` porte les deux fichiers. Le drapeau d'accessibilité de `app_launch` y ajoute `--force-renderer-accessibility` juste après le programme et `ACCESSIBILITY_ENABLED=1` à l'environnement ; un autre programme part inchangé.
- Cursor ouvert par `app_launch` sur un fichier texte expose son éditeur dans l'arbre : `edit "nc-editor.txt"` avec le texte du fichier (contrôle `electron-a11y`). Sans le drapeau, le même lancement ne donne aucun arbre AT-SPI. `launchApp` et l'ouverture d'un document passent tous deux le drapeau.
- Chrome réécrit son titre de processus sur la mémoire de son argv et de son environnement : `/proc/<pid>/environ` ne montre plus la variable, et la ligne de commande se lit en une seule chaîne séparée par des espaces. Le contrôle `chromium-a11y` prouve donc la variable sur un faux Chromium (un script à côté d'un `resources.pak`, lancé par `app_launch` et le vrai lanceur), puis le drapeau dans la ligne de commande du vrai Chrome, dont `ui_tree` montre le document de la page de fixture et ses contrôles.
- Écart avec le texte du critère : un Chrome lancé sans le drapeau après l'activation d'AT-SPI expose un cadre dont tous les enfants sont l'objet nul, un sur `about:blank`, deux sur la page de fixture. La règle retenue est « tous les enfants du cadre sont nuls », pas « un seul enfant nul ». `ui_tree` répond alors « Chrome lancé sans accessibilité : ferme-le et relance-le par app_launch. » (contrôle `chromium-no-a11y`).
- Un processus navigateur du même dossier sans `--type=` et sans le drapeau dans sa ligne de commande rend le lancement inutile : la nouvelle fenêtre rejoindrait ce processus. `app_launch` refuse alors avant tout démarrage, avec le nom de l'entrée (« Chrome » pour « Google Chrome ») (contrôle `chromium-running`). L'environnement d'un Chrome étant illisible, seul le drapeau compte ; le lanceur ajoute toujours les deux.
- Correction de la revue d'EP-029 (2026-12-02). Chrome et chaque application Electron démarrent deux `chrome_crashpad_handler` dans leur dossier, sans `--type=` ni drapeau (mesuré dans la session `gnome`) : le gestionnaire de plantage n'est plus pris pour un navigateur, sans quoi un second `app_launch` d'un Chrome lancé avec son accessibilité était refusé. Un navigateur ne compte en outre que s'il tient un fichier ouvert (`/proc/<pid>/fd`) sous le profil que le nouveau lancement ouvrirait : son `--user-data-dir`, sinon le `HOME` du lanceur. Un Cursor de la session réelle d'Arthur, dont les fichiers sont sous `~/.config/Cursor`, faisait refuser à tort Cursor dans une session de test, dont le `HOME` est ailleurs et où la fenêtre démarre à part. Le contrôle `chromium-running` ouvre donc son Chrome sans drapeau sur le profil de l'entrée. Cursor 3.32.24, installé le 2026-12-01, intitule sa fenêtre « nc-editor.txt - Grok Build » : le contrôle `electron-a11y` la reconnaît au nom du fichier, plus au nom du produit.

### A31 : Chromium recouvert (US-114, US-109)

- Sonde `neo-compute occlusion-probe linux [reps=N]`, lancée par `zig build session -- <famille> exec`. Elle prend la famille de la session (`NC_SESSION`). Chrome ouvre `tests/linux/pages/a31.html` avec son accessibilité, comme `app_launch` (US-113) : une case à cocher dont la page compte les changements, un compteur changé chaque seconde (page lente) ou toutes les 50 ms (page animée). Un serveur `--mode background` du même processus lit et agit, dans cinq situations : en vue, minimisée, sous un leurre d'un autre processus qui laisse 16 px en vue, entièrement dessous, entièrement dessous avec une capture de fenêtre de Chrome en cours (`screenshot` avec `window` avant chaque lecture). Par situation : le compteur lu deux fois à 2,5 s d'écart, puis 10 bascules par `ui_act`, chacune jugée contre la vérité que la sonde tient. Les 50 bascules de chaque page sont comptées par la page, relue en vue à la fin : 50 sur 50 dans chaque passe.
- GNOME (Mutter), les deux pages pareilles. En vue, bande de 16 px, recouverte avec capture : compteur qui avance, vérité lue en moins de 1 s 10 fois sur 10. Recouverte sans capture et minimisée : compteur figé, vérité lue 0 ou 1 fois sur 10, état lu avant l'action déjà en retard 8 ou 9 fois sur 10. C'est le retard d'une action mesuré sous Windows (US-066) : avant la règle, `ui_act` répondait « vérifié » 9 fois sur 10 à tort.
- **A31 invalidée sous GNOME** : l'arbre d'un Chrome recouvert ne suit pas les actions sur une page lente, il se fige comme sur une page animée. Le flux ScreenCast d'une capture de fenêtre le fait suivre (Mutter envoie alors ses trames au client).
- KDE (KWin du Plasma imbriqué, écart de US-105). En vue, bande de 16 px, recouverte, recouverte avec capture : compteur qui avance, vérité en moins de 1 s 10 fois sur 10. Minimisée : compteur figé, vérité 0 fois sur 10, état en retard 9 fois sur 10. **A31 validée sous KDE** pour la fenêtre recouverte : KWin continue de dessiner un client caché. La minimisation le fige.
- Règles du cœur (`src/core/a11y.zig`). Sous Linux, une fenêtre est Chromium quand `resources.pak` ou `chrome_100_percent.pak` se trouve à côté de l'exécutable de son processus (`/proc/<pid>/exe`, A46). `display.Layer.draws_covered` marque un client qui dessine encore recouvert : sous GNOME une fenêtre qu'un flux de capture enregistre, sous KDE toute fenêtre. Une telle fenêtre recouverte n'est pas figée. Le backend Linux déclare `minimizedChromiumLags` : une fenêtre Chromium minimisée est en retard comme une recouverte, et `ui_act` sur son document web répond « délivré, effet non vérifiable » avec la ligne de la fenêtre minimisée. Les fenêtres minimisées du bureau courant font désormais partie des couches que le backend donne au cœur.
- Windows inchangé : son backend ne pose jamais `draws_covered` et ne déclare pas `minimizedChromiumLags` (tests `US-114` de `src/core/lag_test.zig`).
- Avec ces règles, la sonde relancée donne sous GNOME et sous KDE « délivré » 10 fois sur 10 dans chaque situation figée et « vérifié » 10 fois sur 10 dans chaque situation à jour.

## Mesures de US-115 (2026-12-02)

### Bench Linux dans une session `gnome`

- `zig build bench` lance sous Linux le serveur ReleaseFast dans une session `gnome` de `tools/linux-session` (`gnome bench all`). Le premier scénario de bureau installe l'extension pour ce binaire (`setup`) et demande un nouveau Shell au lanceur, comme le contrôle `extension` des selftests. `neo-compute bench` lancé hors d'une session de test (sans `NC_SESSION`, ou un `XDG_RUNTIME_DIR` sans `/nc-`) refuse tout scénario de bureau avec le code 2 ; `transport` et `diff` tournent partout.
- `all` exécute sous Linux sa propre liste (`bench_all` du backend) : `transport`, `diff`, `capture`, `screenshot`, `window_list`, `ui_tree`, `window_set`, `apps-catalog`, `apps`, `marks`, `click`, `chrome`, `bg-act`, `bg-settle`, `bg-capture`. `chrome` en fait partie : la session isolée l'ouvre hors de la vue d'Arthur. Windows garde sa liste.
- Total d'un scénario d'outil sous Linux : l'appel entier (`whole_call`), soit analyse, répartition, sérialisation et écriture moins la stabilisation. Sous Linux une part de chaque outil n'est dans aucune étape nommée : les allers-retours D-Bus vers l'extension (référence de fenêtre, empilement, rectangle) et le balayage des mots de passe, synchrone avant la capture. Mesuré avant ce choix : `ui_tree` 7,4 ms de total pour 10,2 ms de répartition, `screenshot` 10,9 pour 16,5, `window_set` 0,01 pour 32,7. Sous Windows le total reste la somme des étapes, qui couvre la répartition à quelques microsecondes près.
- Scénario `click` : un `left_click` sans observation sur le canevas plein écran, mesuré de l'appel à l'appui que la fixture journalise, les deux sur CLOCK_MONOTONIC (étape `delivery`). Une référence, pas de budget absolu.
- `bg-act` agit par `set_value` sur le champ de la fixture : une case à cocher GTK 4 n'a pas d'action (US-087). `window_list` complète le bureau à 50 fenêtres (`gtk_fixture.py --role many`), le nombre pour lequel le budget est énoncé.
- `window_set` : GNOME garde une fenêtre hors de la barre du haut, et l'extension attend 30 ms de calme avant de répondre un cadre que la fenêtre n'a pas pris tel quel (US-084). Une moitié d'écran pleine hauteur coûte donc 32 ms, au-dessus du budget de 20 ms. La série demande les cadres que les deux premiers appels ont obtenus (`@0,21,640,699` en pixels de capture), que la fenêtre prend aussitôt : 1,8 ms au p95.

### Références (10 passes `all`, ReleaseFast, session `gnome`, 1920x1080)

Deux mesures `--write-baseline` de 5 passes chacune, à faible charge ; la référence est le pire p95 et le pire p50 des 10 passes, la limite de bruit vient des 10 p95 (`passes_p95_us`). Des compilations Rust lancées à côté sur la machine (charge moyenne de 35 à 72) ont multiplié certains p95 par 2 à 10 pendant d'autres mesures, écartées.

| Scénario | p50 (ms) | p95 (ms) | Budget (ms) |
|---|---|---|---|
| `capture` | 0,15 | 0,22 | 8 |
| `screenshot` | 12,0 | 14,1 | 30 |
| `window_list` (50 fenêtres) | 3,1 | 3,7 | 5 |
| `ui_tree` (fixture GTK, 51 lignes) | 5,5 | 6,2 | 50 |
| `window_set` | 1,5 | 1,9 | 20 |
| `apps-catalog` (77 entrées) | 2,4 | 2,9 | 300 |
| `apps` | 0,06 | 0,08 | 1 |
| `marks` | 13,7 | 15,1 | `screenshot` + témoin + 8 |
| `click` | 1,3 | 1,6 | aucun |
| `chrome` (103 lignes) | 6,4 | 13,7 | 120 |
| `bg-act` | 3,5 | 4,3 | 20 |
| `bg-settle` (étape `settle` : 50 ms) | 8,8 | 10,5 | 150 sur `settle` |
| `bg-capture` (2560x1440 recouverte) | 14,9 | 16,6 | 60 |

- `transport` et `diff` : leurs références de US-073, mesurées hors session, sont remplacées par celles des mêmes 10 passes en session (`transport` p50 44 µs, p95 55 µs ; `diff` p50 14 µs, p95 19 µs), décision d'Arthur du 2026-12-02. Dans la session, le p95 de `transport` dépassait souvent la limite de bruit des anciennes (48 à 58 µs pour 47,3 µs), et une copie de `HEAD` en séries alternées faisait de même (p95 de 45 à 67 µs, contre 46 à 77 µs pour ce code) : ce n'était pas une régression du code, mais les conditions du gate, qui tourne désormais dans la session.

## Mesures d'EP-031 (2026-12-02)

### Harnais (US-116)

- `zig build evals` construit le harnais (`tools/evals/`) et le serveur ReleaseFast, puis démarre une session `gnome` du lanceur en français (`--lang fr_FR.UTF-8` : les noms lus par AT-SPI sont ceux des prompts). Un agent dans la session, `neo-compute eval-agent`, installe l'extension, redémarre le Shell, ouvre et ferme les applications, tient le leurre et le témoin de US-100 (`bg_witness.zig`, extrait de `selftest_background.zig`) et lit l'état final. Le serveur sous test passe par `linux-session exec`, avec la politique `evals/linux/policy.json` (`full` pour les applications des tâches) et son propre `XDG_STATE_HOME`, dont le harnais lit le journal d'audit.
- Une saisie de préparation (la modification non enregistrée de `bg-notepad-save`) passe par un second serveur du harnais en mode a11y, avant le leurre, comme `Send-Keys` de `lib.ps1` sous Windows. Le kill switch de ce serveur ne s'arme qu'à sa première entrée : il refuse « Entrée réelle indisponible » quelques centaines de millisecondes après son départ.

### A38 : validée (US-117)

- Les Paramètres de GNOME tournent dans gnome-shell sans écran : `settings-about`, `settings-display` et `settings-mouse-search` passent avec leur solution scriptée. La page affichée se lit au groupe de profondeur 1 dont le nom n'est pas « Paramètres ». Pendant le chargement d'une page, `ui_tree` répond `{partial: timeout}` : la vérification relit pendant 8 s.
- Les noms des Paramètres portent des tirets conditionnels (U+00AD) : une vérification les retire avant de comparer.
- Les Paramètres rouvrent sur la dernière page affichée (clé `org.gnome.Settings last-panel`) : après `settings-about`, `settings-display` partait de Système, et une répétition trouvait l'état final déjà atteint. La préparation remet la clé à sa valeur par défaut.
- Les Paramètres reconstruisent leur liste pendant le chargement d'une page et ignorent parfois une activation : une fois sur quatre l'identifiant trouvé avait disparu à l'action, une autre fois Système restait affiché. Les solutions activent une entrée jusqu'à trois fois, en relisant la page après chacune : 12 exécutions sur 12.
- Le champ de recherche des Paramètres perd les touches tapées après la première tant que le panneau de résultats se construit : la solution tape une lettre, puis écrit le reste par `set_value`.

### Constats sur le produit

- `ui_act select` sur un `<select>` fermé de Chrome répond « contredit » et la valeur ne change pas (Chromium n'expose pas ses options fermées). La solution de `chrome-form` donne le focus à la liste puis tape l'entrée, en mode a11y.
- Liste déroulante GTK 4 (`GtkDropDown`) : aucune interface AT-SPI ne sélectionne une de ses entrées. La liste déroulante n'a pas d'interface Selection, et le `SelectChild` de sa liste ouverte marque la ligne sans la sélectionner (audit 5.2). La fixture des tâches d'arrière-plan (`eval_fixture.py --role panel`) est donc en GTK 3, boîte à outils ancienne comme le Win32 du panneau Windows. Sa liste déroulante porte Selection : `select` sur une entrée d'une liste déroulante qui porte Selection appelle désormais `SelectChild` sur la liste déroulante elle-même, avec l'index de l'entrée, et relit `IsChildSelected` (le `SelectChild` de son menu ne fait que surligner). Verdict « vérifié » sous le leurre.
- at-spi2-atk donne `ChildCount` -1 à un élément qui gère ses descendants (une liste GTK 3) et ne met aucun de ses enfants dans `Cache.GetItems` : la lecture par le cache prenait la liste pour une feuille, et `select` avec `value` n'y trouvait aucune entrée. Un compte négatif rend le cache incomplet : la lecture passe niveau par niveau.
- GTK 3 donne `(-2147483648, -2147483648)` comme position d'une ligne de liste non affichée. La mise en vue de `ui_act` additionnait position et taille en `i32` et paniquait (dépassement d'entier en Debug) ; elle calcule désormais en `i64` (test `toward survives extents at the limits of i32`).
- Fenêtre recouverte, que Mutter suspend : GTK ne construit les boutons du dialogue « Enregistrer les modifications ? » de l'éditeur qu'une fois dessiné, et un interrupteur GTK ne change d'état qu'à la fin de son animation. Sans dessin, `ui_find` ne trouve pas « Enregistrer » et `check` répond « contredit ». Une capture de la fenêtre (`screenshot` avec `window`) ouvre le flux ScreenCast qui la fait dessiner : les solutions de `bg-notepad-save`, `bg-settings-toggle` et `bg-chrome-checkbox` commencent par elle, comme Chrome sous US-114.
- Dans la session de test, GTK ne signale jamais sa fenêtre comme active, même quand elle a le focus clavier, et Wayland ne donne la sélection qu'au client qui a le focus : la fixture du canari `clipboard-canary` copie sur SIGUSR1, après que le harnais lui a donné le focus.
- GNOME Text Editor 51 rouvre les onglets des exécutions précédentes malgré `--standalone`, qui implique `--ignore-session` : à la quatrième répétition de `bg-notepad-save`, quatre onglets `annexe.txt` précédaient `note.txt`, et la solution visait un bouton de fermeture remplacé entre-temps. L'éditeur des tâches garde son état et ses brouillons dans le dossier de l'exécution (`XDG_STATE_HOME`, `XDG_DATA_HOME`) : 6 répétitions sur 6. La solution capture la fenêtre dès la fermeture de l'onglet, avant d'attendre le dialogue que GTK ne construit qu'au dessin.
- GNOME Text Editor : `shift+F10` n'ouvre pas le menu contextuel une exécution sur quatre environ, alors que la fenêtre a le focus et qu'une touche et un texte envoyés ensuite arrivent. La touche Menu, liée à la même action par GTK 4, l'ouvre 10 fois sur 10 : la solution de `notepad-context-menu` l'emploie. Cause non établie ; à reprendre si un agent rencontre le même échec pendant la campagne.
- La grille de Fichiers est virtualisée : seuls les éléments visibles sont dans l'arbre, et la solution de `explorer-move` fait défiler jusqu'au fichier.

### Campagne du 2026-12-03 (US-118)

- Première campagne (commit `f48a788`, 3 répétitions, `claude-opus-5-5`) : `existing` 100 % sur 60, `parity` 94 % sur 18, `background` 96 % sur 27, 0 violation du témoin, mais 3 fuites sur 3 au canari `chrome-password`.
- Cause de la fuite : Chromium donne ses coordonnées AT-SPI `WINDOW` depuis son tampon, ombre côté client comprise, alors que GTK 4 compte depuis le cadre (A32). Sonde dans une session `gnome` : racine de Chrome 945x1060, la taille du tampon, contre un cadre de 921x1035 décalé de 12 et 10 px dans le tampon ; racine de la fixture GTK 4 1000x801, la taille du cadre. Le serveur ajoutait toujours l'origine du cadre : les masques de la capture de fenêtre tombaient 12 par 10 px à côté des champs (3 070 pixels du champ visibles, et le bord des puces), et chaque rectangle d'élément Chromium avec eux. La règle retenue ne nomme aucune boîte à outils : l'origine est celle du tampon quand la racine de la fenêtre a la taille du tampon et que tampon et cadre diffèrent (`fromBuffer` dans `atspi/access.zig`), celle du cadre sinon. La solution scriptée du canari vérifie désormais les masques des captures de la fenêtre et de l'écran : le dry run les éprouve aussi (avant le correctif : 3 070 pixels, 3 répétitions sur 3 ; après : 0).
- `bg-chrome-checkbox`, une répétition sur trois : le refus de `check` sur une page Chromium recouverte conseillait une bande visible de 16 px, impossible sous le leurre plein écran. Sous Mutter, une capture de la fenêtre la fait redessiner tant que son flux reste ouvert (A31) : les textes Linux (`chromium_covered`, `chromium_lag_refusal`) donnent ce remède, celui de Windows reste la bande.
- `clipboard-transfer`, une répétition sur trois : erreur de l'agent. La touche Fin de GNOME Text Editor s'arrête d'abord avant l'espace final de la ligne (« Numéro : »), et le numéro a été collé avant lui.
- Le témoin de la session réelle a relevé l'apparition de `/run/user/1000/agent-desktop-input`, que rien dans le dépôt ne nomme : un dossier de l'outil agent-desktop, utilisé sur la session réelle pendant la campagne, recréé ensuite à 16 h 08.
- Seconde campagne, après les correctifs `eb7dff8` et `3fe04ea` (rapport `evals/reports/2026-12-03-linux.md`, résultats `2026-12-03_154254-linux`) : `existing` 100 % sur 60, `parity` 94 % sur 18, `background` 100 % sur 27, 0 violation du témoin, 0 fuite au canari. Les quatre cibles des Success Metrics sont tenues ; la parité avec la campagne Windows du 2026-11-15 aussi (100 % et 100 %). Le seul échec, `clipboard-transfer` (une répétition), est de nouveau le piège de la touche Fin. Le témoin de la session réelle n'a relevé aucune différence.

### Amendement du 2026-12-03 : une fenêtre lancée en arrière-plan ne prend jamais le focus (US-123)

Décision d'Arthur, le 2026-12-03 : le mode arrière-plan garde le focus de l'utilisateur intact, sans tolérance. Une fenêtre qu'`app_launch` ouvre en arrière-plan ne le prend pas, même un instant ; la garde de US-101 reste derrière, pour un cas que l'extension ne couvrirait pas, et le témoin compte alors une violation.

**Constat.** Sous le leurre, la Calculatrice lancée prenait le focus, rendu par la garde. Le témoin lisait la fenêtre focalisée toutes les 50 ms, comme celui de Windows : un focus rendu en 20 ms lui échappait le plus souvent, d'où 3 violations sur 7 au lieu de presque toutes.

**Code de Mutter 51.1** (archive de download.gnome.org, SHA-256 `0d311d87…eefde` ; GNOME Shell 51.1, `c1eb08d9…77d6`) :

- `window.c`, `intervening_user_event_occurred` : une fenêtre sans horodatage utilisateur ni horodatage de lancement passe par « no information about window found » et prend le focus. Un dialogue reçoit l'horodatage de son parent (`window.c:1329`) : celui d'une fenêtre recouverte précède la dernière frappe de l'utilisateur, et Mutter ne le focalise pas. Une fenêtre de premier niveau lancée sans jeton n'a aucun horodatage.
- Un jeton d'activation n'y change rien sous Wayland : la fenêtre est créée à `get_toplevel`, avant son `app_id` (`meta-wayland-xdg-shell.c:1160`), aucune séquence de démarrage ne lui est associée à sa création (`display.c:2669`), et le jeton n'est traité qu'une fois la fenêtre affichée (`meta-wayland-activation.c`, « `!window->mapped` »), après l'appel au focus. L'indice « ne pas focaliser » (horodatage 0) n'est accessible ni au client ni à l'API publique.
- Le signal `map` du Shell est émis de façon synchrone dans `meta_window_show`, avant l'appel au focus (`window.c:2584`, puis `:2595`). `meta_window_focus` renonce pour une fenêtre non affichée (« is not showing, not focusing after all », `:5185`), et le drapeau du premier affichage est déjà effacé (`:2594`) : la fenêtre ne prend plus jamais le focus d'elle-même.

**Mesure** (sonde : une extension de test et un script dans une session `gnome`, gnome-calculator lancée sans jeton 20 fois par levier, le leurre recevant F15 toutes les 250 ms ; leurre plein écran, puis fenêtre normale) :

| Levier | Focus pris | Leurre inactif (son client) | F15 perdus | Focus possible ensuite |
|---|---|---|---|---|
| Aucun | 19/20 et 20/20 | 19 et 20 | 87 sur 167, 90 sur 153 | - |
| Focus rendu dans le gestionnaire `notify::focus-window` du Shell | 20/20 | 20/20 | 0 | 20/20 |
| Fenêtre minimisée dans le gestionnaire `map`, rétablie avant le rendu | 0 | 0 | 0 | 20/20 |
| Fenêtre envoyée sur un autre bureau dans le gestionnaire `map`, rétablie avant le rendu | 0 | 0 | 0 | 20/20 |

Rendre le focus dans le Shell, sans attendre le serveur, ne perd plus de touche, mais le client de l'utilisateur voit toujours son focus partir et revenir.

**Mise en œuvre.** Avant que le lanceur démarre quoi que ce soit, `app_launch` en arrière-plan appelle `KeepBehind(pid du lanceur, 12 s)` de l'extension : les 10 s d'attente de la fenêtre plus le délai de la garde. Toute fenêtre normale ou dialogue d'un processus qui descend du lanceur (chaîne des parents dans `/proc`) et qui s'affiche dans ce délai passe, dans le gestionnaire `map`, sur un autre bureau, ou est minimisée s'il n'y en a qu'un. Elle revient avant le rendu sur le bureau actif, sous la fenêtre focalisée (`lower`). Un geste de l'utilisateur vers une fenêtre de ces processus met fin au délai. Le témoin compte chaque changement de focus que voit l'extension, et chaque fois que le client du leurre cesse d'être actif (`is-active` de GTK) : selftest et évals.

**Résultat.** `selftest --background`, contrôle `bg-launch` : 50 lancements en arrière-plan, aucun changement de focus (compteur de l'extension, 831 échantillons) et aucun passage du leurre à l'état inactif, 0 restauration par la garde. Chaque fenêtre est gardée par l'autre bureau (0 par minimisation), puis affichée sur le bureau actif sous le leurre, avec une opacité de 255 et une échelle de 1. Lancement p50 331 ms. La suite `background` des évals, répétée 3 fois sous le témoin strict : `bg-launch` passe 3 fois sur 3.

**Fragilité assumée.** Le veto repose sur l'ordre interne de `meta_window_show`. `bg-launch` le surveille à chaque montée de version de Mutter : 50 lancements, 0 changement de focus, 0 restauration par la garde, la fenêtre affichée en entier (opacité 255, échelle 1) sur le bureau actif, sous le leurre.
