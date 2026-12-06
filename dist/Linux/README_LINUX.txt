========================================================================
             MEDLINK CONNECT — PAQUETE DE INSTALACIÓN LINUX
========================================================================

INSTALACIÓN EN 1 CLIC:

1. Haz doble clic en "MedLinkConnect_Linux_<arch>.run".
   (También puedes ejecutar ./MedLinkConnect_Linux_<arch>.run en una terminal.)
   No lo ejecutes con sudo ni como root.
2. Si el sistema no abre el archivo (por ejemplo, tras descargarlo del navegador),
   dale permiso de ejecución y vuelve a intentarlo:
     chmod +x MedLinkConnect_Linux_<arch>.run
     ./MedLinkConnect_Linux_<arch>.run
3. El instalador copia la aplicación a ~/.local/share/medlink_connect
   y crea accesos directos en el Menú de Aplicaciones y el Escritorio.
4. Inicia "MedLink Connect" desde tu Menú o Escritorio.

ALTERNATIVA PORTABLE:

- Extrae MedLinkConnect_Linux_<arch>.tar.gz y ejecuta
  ./instalar_medlink_connect.sh.

ALTERNATIVA DEBIAN/UBUNTU:

- sudo apt install ./medlink-connect_<version>_<arch>.deb

NOTAS:

- El cliente RDP embebido (FreeRDP 3) enlaza dinámicamente libfreerdp3-3,
  libfreerdp-client3-3 y libwinpr3-3. El paquete .deb las instala
  automáticamente; en el paquete portable (.run / .tar.gz) son obligatorias
  para que el binario pueda arrancar (verifica con "ldd bundle/medlink_connect"):
    sudo apt install libfreerdp3-3 libfreerdp-client3-3 libwinpr3-3
  Solo una compilación personalizada con MEDLINK_ALLOW_EXTERNAL_RDP=1 puede
  arrancar sin esas bibliotecas usando únicamente el cliente externo.
- El cliente externo (Remmina o xfreerdp3) NO se instala automáticamente al
  abrir la aplicación: solo se verifica y ofrece instalarlo si eliges usar el
  cliente externo o si el motor embebido no está disponible.
  Si prefieres instalarlo manualmente: sudo apt install remmina remmina-plugin-rdp.
- Las rutas del túnel dividido requieren sudo/polkit; la app lo solicita
  cuando hace falta.
- El Wi-Fi usa NetworkManager (nmcli). Requiere NetworkManager activo y un
  usuario autorizado para gestionar conexiones. Si nmcli no está instalado,
  conecta la red desde los ajustes del sistema y pulsa "Detectar red actual".
- Si aparece "No se encontró el archivo o directorio" al abrir el acceso
  directo, reinstala con el .run actualizado sin sudo. El instalador verifica
  que exista ~/.local/share/medlink_connect/medlink_connect y genera el
  acceso con la ruta absoluta correcta.

========================================================================
