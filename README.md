# Seedbox

## Mise en route
1. Sur github.com, crée un dépôt (public ou privé).
2. « Add file » puis « Upload files » : glisse **le contenu** de ce dossier (pas le dossier lui-même), puis « Commit changes ».
3. Vérifie que `.github/workflows/ipa.yml` est présent. Sinon : « Add file » puis « Create new file », tape ce chemin et colle son contenu.
4. Onglet « Actions » : attends la coche verte. En cas de croix rouge, ouvre l’étape en échec et copie les lignes contenant `error:`.
5. En bas de la page du build, télécharge `Seedbox-ipa`, décompresse-le dans Fichiers, puis importe `Seedbox.ipa` dans LiveContainer avec « + ».
6. Si « Envoyer un fichier » ne réagit pas, active « Fix File Picker » dans les réglages de l’app dans LiveContainer.

## Limites de cette version
- FTP simple uniquement (pas encore FTPS ni SFTP) : le mot de passe circule en clair.
- La limite en minutes est une estimation (débit moyen du fichier). VLC garde en plus quelques Mo d’avance.
- Le cache de lecture est effacé à la fermeture du lecteur.
- La lecture en arrière-plan n’est pas gérée.
