{ pkgs, config, options, lib, utils, ... }:

let
  inherit (lib)
    attrNames
    attrValues
    zipAttrsWith
    flatten
    mkAfter
    mkOption
    mkDefault
    mkIf
    mkMerge
    mapAttrsToList
    types
    foldl'
    unique
    concatMap
    concatMapStrings
    listToAttrs
    escapeShellArg
    escapeShellArgs
    recursiveUpdate
    all
    filter
    filterAttrs
    concatStringsSep
    concatMapStringsSep
    catAttrs
    optional
    optionalString
    literalExpression
    elem
    mapAttrs
    intersectLists
    any
    id
    head
    last
    hasPrefix
    stringLength
    optionalAttrs
    ;

  inherit (utils)
    escapeSystemdPath
    fsNeededForBoot
    ;

  inherit (pkgs.callPackage ./lib.nix { })
    splitPath
    concatPaths
    parentsOf
    duplicates
    ;

  cfg = config.environment.persistence;
  users = config.users.users;
  allPersistentStoragePaths = zipAttrsWith (_name: flatten) (filter (v: v.enable) (attrValues cfg));
  inherit (allPersistentStoragePaths) files directories;

  # Only used to refuse scripted stage 1. NixOS 26.11 removed it
  # together with the boot.initrd.systemd.enable option; reading the
  # removed option's value throws, so check that it still exists
  # (removed options are made invisible) before reading it.
  scriptedStage1 =
    options.boot.initrd.systemd.enable.visible or true
    && !config.boot.initrd.systemd.enable;

  defaultPerms = {
    mode = "0755";
    user = "root";
    group = "root";
  };

  # Every persisted directory and file is a bind mount from its
  # persistent storage, made by a mount unit: systemd orders a mount
  # unit after the mounts of its own path and of its source, so a file
  # is never mounted before the directory containing it, which would
  # then cover it.
  dirMounts = map (d: { path = concatPaths [ "/" d.dirPath ]; isFile = false; inherit (d) persistentStoragePath hideMount volatile; }) directories;
  fileMounts = map (f: { path = concatPaths [ "/" f.filePath ]; isFile = true; inherit (f) persistentStoragePath hideMount volatile; }) files;
  persistMounts = dirMounts ++ fileMounts;

  # Directories are file system entries.
  bindMounts = listToAttrs (map
    (m: {
      name = m.path;
      value = {
        device = concatPaths [ m.persistentStoragePath m.path ];
        fsType = "none";
        noCheck = true;
        options = [ "bind" "X-fstrim.notrim" ]
          ++ optional m.hideMount "x-gvfs-hide";
        depends = [ m.persistentStoragePath ];
      };
    })
    dirMounts);

  # A bind mount unit for a persisted path below root ("/", or
  # "/sysroot" in the initrd). It is conditional on its source, which
  # file system entries cannot be: systemd creates a missing bind mount
  # source as a directory, with default permissions. That would
  # permanently turn a persisted file into a directory if its creation
  # ever failed; skipped, the path is visibly not persisted instead.
  # Files are always mounted by these units, directories only in the
  # initrd.
  mkBindMountUnit = root: m:
    let
      what = concatPaths [ root m.persistentStoragePath m.path ];
    in
    {
      inherit what;
      where = concatPaths [ root m.path ];
      type = "none";
      options = concatStringsSep "," ([ "bind" ] ++ optional m.hideMount "x-gvfs-hide");
      unitConfig.ConditionPathExists = what;
    };

  # Which persisted paths can already be mounted in the initrd. NixOS
  # mounts file systems needed for boot there; a persisted path
  # qualifies too when everything mounted on its ancestors, and on its
  # source's ancestors, is mounted in the initrd. Mounting it there,
  # before NixOS activation runs, means nothing - activation included -
  # sees the path before it is in place. Volatile storage is only
  # populated by activation, so its mounts stay in stage 2.
  fsByMountPoint = listToAttrs (map (fs: { name = fs.mountPoint; value = fs; }) (attrValues config.fileSystems));
  persistMountByPath = listToAttrs (map (m: { name = m.path; value = m; }) persistMounts);
  inInitrdFstab = path: fsByMountPoint ? ${path} && fsNeededForBoot fsByMountPoint.${path};
  hasInitrdMountUnit = m:
    !m.volatile
    && !(inInitrdFstab m.path)
    && availableInInitrd m.path
    && availableInInitrd (concatPaths [ m.persistentStoragePath m.path ]);
  mountedInInitrd = path:
    if persistMountByPath ? ${path} then
      inInitrdFstab path || hasInitrdMountUnit persistMountByPath.${path}
    else if fsByMountPoint ? ${path} then
      inInitrdFstab path
    else
      # Not a mount point: nothing to wait for.
      true;
  availableInInitrd = path: all mountedInInitrd (parentsOf path);

  mkInitrdBindMount = m:
    let
      unit = mkBindMountUnit "/sysroot" m;
      # Mounts made by these units are conditional, so a unit must also
      # check that the nearest one above it took place; otherwise it
      # would mount into the directory that one was meant to cover.
      conditionalAncestors = filter
        (p: persistMountByPath ? ${p} && hasInitrdMountUnit persistMountByPath.${p})
        (parentsOf m.path);
    in
    unit // {
      # Wanted, not required: a mount that fails here is retried by its
      # stage 2 unit instead of stopping the boot. A source that does
      # not exist yet is left to activation to create, with the declared
      # type and permissions, and to the stage 2 unit to mount.
      wantedBy = [ "initrd-fs.target" ];
      before = [ "initrd-fs.target" ];
      unitConfig = unit.unitConfig // {
        DefaultDependencies = false;
      } // optionalAttrs (conditionalAncestors != [ ]) {
        ConditionPathIsMountPoint = concatPaths [ "/sysroot" (last conditionalAncestors) ];
      };
    };
in
{
  options = {

    environment.persistence = mkOption {
      default = { };
      type =
        let
          inherit (types)
            attrsOf
            bool
            listOf
            submodule
            nullOr
            path
            str
            coercedTo
            ;
        in
        attrsOf (
          submodule (
            { name, config, ... }:
            let
              commonOpts = {
                options = {
                  persistentStoragePath = mkOption {
                    type = path;
                    default = config.persistentStoragePath;
                    defaultText = "environment.persistence.‹name›.persistentStoragePath";
                    description = ''
                      The path to persistent storage where the real
                      file or directory should be stored.
                    '';
                  };
                  home = mkOption {
                    type = nullOr path;
                    default = null;
                    internal = true;
                    description = ''
                      The path to the home directory the file is
                      placed within.
                    '';
                  };
                  enableDebugging = mkOption {
                    type = bool;
                    default = config.enableDebugging;
                    defaultText = "environment.persistence.‹name›.enableDebugging";
                    internal = true;
                    description = ''
                      Enable debug trace output when running
                      scripts. You only need to enable this if asked
                      to.
                    '';
                  };
                  volatile = mkOption {
                    type = bool;
                    default = config.volatile;
                    defaultText = "environment.persistence.‹name›.volatile";
                    internal = true;
                    description = ''
                      Whether the storage the file or directory is
                      placed in is volatile.
                    '';
                  };
                };
              };
              dirPermsOpts = {
                user = mkOption {
                  type = str;
                  description = ''
                    If the directory doesn't exist in persistent
                    storage it will be created and owned by the user
                    specified by this option.
                  '';
                };
                group = mkOption {
                  type = str;
                  description = ''
                    If the directory doesn't exist in persistent
                    storage it will be created and owned by the
                    group specified by this option.
                  '';
                };
                mode = mkOption {
                  type = str;
                  example = "0700";
                  description = ''
                    If the directory doesn't exist in persistent
                    storage it will be created with the mode
                    specified by this option.
                  '';
                };
              };
              fileOpts = {
                options = {
                  file = mkOption {
                    type = str;
                    description = ''
                      The path to the file.
                    '';
                  };
                  hideMount = mkOption {
                    type = bool;
                    default = config.hideMounts;
                    defaultText = "environment.persistence.‹name›.hideMounts";
                    example = true;
                    description = ''
                      Whether to hide the bind mount from showing up
                      as a mounted drive.
                    '';
                  };
                  createIfMissing = mkOption {
                    type = bool;
                    default = true;
                    example = false;
                    description = ''
                      Whether to create the file, empty, in persistent
                      storage if it doesn't exist there yet. Disable
                      it for a file that something else must create
                      with specific contents or permissions; it is
                      then mounted once it exists.
                    '';
                  };
                  parentDirectory =
                    commonOpts.options //
                    mapAttrs
                      (_: x:
                        if x._type or null == "option" then
                          x // { internal = true; }
                        else
                          x)
                      dirOpts.options;
                  filePath = mkOption {
                    type = path;
                    internal = true;
                  };
                };
              };
              dirOpts = {
                options = {
                  directory = mkOption {
                    type = str;
                    description = ''
                      The path to the directory.
                    '';
                  };
                  hideMount = mkOption {
                    type = bool;
                    default = config.hideMounts;
                    defaultText = "environment.persistence.‹name›.hideMounts";
                    example = true;
                    description = ''
                      Whether to hide bind mounts from showing up as
                      mounted drives.
                    '';
                  };
                  # Save the default permissions at the level the
                  # directory resides. This used when creating its
                  # parent directories, giving them reasonable
                  # default permissions unaffected by the
                  # directory's own.
                  defaultPerms = mapAttrs (_: x: x // { internal = true; }) dirPermsOpts;
                  dirPath = mkOption {
                    type = path;
                    internal = true;
                  };
                } // dirPermsOpts;
              };
              rootFile = submodule [
                commonOpts
                fileOpts
                ({ config, ... }: {
                  parentDirectory = mkDefault (defaultPerms // rec {
                    directory = dirOf config.file;
                    dirPath = directory;
                    inherit (config) persistentStoragePath;
                    inherit defaultPerms;
                  });
                  filePath = mkDefault config.file;
                })
              ];
              rootDir = submodule ([
                commonOpts
                dirOpts
                ({ config, ... }: {
                  defaultPerms = mkDefault defaultPerms;
                  dirPath = mkDefault config.directory;
                })
              ] ++ (mapAttrsToList (n: v: { ${n} = mkDefault v; }) defaultPerms));
            in
            {
              options =
                {
                  enable = mkOption {
                    type = bool;
                    default = true;
                    description = "Whether to enable this persistent storage location.";
                  };

                  persistentStoragePath = mkOption {
                    type = path;
                    default = name;
                    defaultText = "‹name›";
                    description = ''
                      The path to persistent storage where the real
                      files and directories should be stored.
                    '';
                  };

                  users = mkOption {
                    type = attrsOf (
                      submodule (
                        { name, config, ... }:
                        let
                          userDefaultPerms = {
                            inherit (defaultPerms) mode;
                            user = users.${name}.name;
                            group = users.${name}.group;
                          };
                          fileConfig =
                            { config, ... }:
                            {
                              parentDirectory = rec {
                                directory = dirOf config.file;
                                dirPath = concatPaths [ config.home directory ];
                                inherit (config) persistentStoragePath home;
                                defaultPerms = userDefaultPerms;
                              };
                              filePath = concatPaths [ config.home config.file ];
                            };
                          userFile = submodule [
                            commonOpts
                            fileOpts
                            { inherit (config) home; }
                            {
                              parentDirectory = mkDefault userDefaultPerms;
                            }
                            fileConfig
                          ];
                          dirConfig =
                            { config, ... }:
                            {
                              defaultPerms = mkDefault userDefaultPerms;
                              dirPath = concatPaths [ config.home config.directory ];
                            };
                          userDir = submodule ([
                            commonOpts
                            dirOpts
                            { inherit (config) home; }
                            dirConfig
                          ] ++ (mapAttrsToList (n: v: { ${n} = mkDefault v; }) userDefaultPerms));
                        in
                        {
                          options =
                            {
                              # Needed because defining fileSystems
                              # based on values from users.users
                              # results in infinite recursion.
                              home = mkOption {
                                type = path;
                                default = "/home/${userDefaultPerms.user}";
                                defaultText = "/home/<username>";
                                description = ''
                                  The user's home directory. Only
                                  useful for users with a custom home
                                  directory path.

                                  Cannot currently be automatically
                                  deduced due to a limitation in
                                  nixpkgs.
                                '';
                              };

                              files = mkOption {
                                type = listOf (coercedTo str (f: { file = f; }) userFile);
                                default = [ ];
                                example = [
                                  ".screenrc"
                                ];
                                description = ''
                                  Files that should be stored in
                                  persistent storage.
                                '';
                              };

                              directories = mkOption {
                                type = listOf (coercedTo str (d: { directory = d; }) userDir);
                                default = [ ];
                                example = [
                                  "Downloads"
                                  "Music"
                                  "Pictures"
                                  "Documents"
                                  "Videos"
                                ];
                                description = ''
                                  Directories to bind mount to
                                  persistent storage.
                                '';
                              };
                            };
                        }
                      )
                    );
                    default = { };
                    description = ''
                      A set of user submodules listing the files and
                      directories to link to their respective user's
                      home directories.

                      Each attribute name should be the name of the
                      user.

                      For detailed usage, check the <link
                      xlink:href="https://github.com/nix-community/impermanence">documentation</link>.
                    '';
                    example = literalExpression ''
                      {
                        talyz = {
                          directories = [
                            "Downloads"
                            "Music"
                            "Pictures"
                            "Documents"
                            "Videos"
                            "VirtualBox VMs"
                            { directory = ".gnupg"; mode = "0700"; }
                            { directory = ".ssh"; mode = "0700"; }
                            { directory = ".nixops"; mode = "0700"; }
                            { directory = ".local/share/keyrings"; mode = "0700"; }
                            ".local/share/direnv"
                          ];
                          files = [
                            ".screenrc"
                          ];
                        };
                      }
                    '';
                  };

                  files = mkOption {
                    type = listOf (coercedTo str (f: { file = f; }) rootFile);
                    default = [ ];
                    example = [
                      "/etc/machine-id"
                      "/etc/nix/id_rsa"
                    ];
                    description = ''
                      Files that should be stored in persistent storage.
                    '';
                  };

                  directories = mkOption {
                    type = listOf (coercedTo str (d: { directory = d; }) rootDir);
                    default = [ ];
                    example = [
                      "/var/log"
                      "/var/lib/bluetooth"
                      "/var/lib/nixos"
                      "/var/lib/systemd/coredump"
                      "/etc/NetworkManager/system-connections"
                    ];
                    description = ''
                      Directories to bind mount to persistent storage.
                    '';
                  };

                  hideMounts = mkOption {
                    type = bool;
                    default = false;
                    example = true;
                    description = ''
                      Whether to hide bind mounts from showing up as mounted drives.
                    '';
                  };

                  enableDebugging = mkOption {
                    type = bool;
                    default = false;
                    internal = true;
                    description = ''
                      Enable debug trace output when running
                      scripts. You only need to enable this if asked
                      to.
                    '';
                  };

                  enableWarnings = mkOption {
                    type = bool;
                    default = true;
                    description = ''
                      Enable non-critical warnings.
                    '';
                  };

                  volatile = mkOption {
                    type = bool;
                    default = false;
                    example = true;
                    description = ''
                      Whether the storage path is volatile, i.e. its
                      contents don't survive a reboot (for example a
                      directory on a tmpfs). Missing source
                      directories are then expected on every boot, so
                      they are created without the warning that
                      otherwise points at lost persistent data.
                    '';
                  };
                };
              config =
                let
                  allUsers = zipAttrsWith (_name: flatten) (attrValues config.users);
                in
                {
                  files = allUsers.files or [ ];
                  directories = allUsers.directories or [ ];
                };
            }
          )
        );
      description = ''
        A set of persistent storage location submodules listing the
        files and directories to link to their respective persistent
        storage location.

        Each attribute name should be the full path to a persistent
        storage location.

        For detailed usage, check the <link
        xlink:href="https://github.com/nix-community/impermanence">documentation</link>.
      '';
      example = literalExpression ''
        {
          "/persistent" = {
            directories = [
              "/var/log"
              "/var/lib/bluetooth"
              "/var/lib/nixos"
              "/var/lib/systemd/coredump"
              "/etc/NetworkManager/system-connections"
              { directory = "/var/lib/colord"; user = "colord"; group = "colord"; mode = "u=rwx,g=rx,o="; }
            ];
            files = [
              "/etc/machine-id"
              { file = "/etc/nix/id_rsa"; parentDirectory = { mode = "u=rwx,g=,o="; }; }
            ];
          };
          users.talyz = { ... }; # See the dedicated example
        }
      '';
    };

    # Forward declare a dummy option for VM filesystems since the real one won't exist
    # unless the VM module is actually imported.
    virtualisation.fileSystems = mkOption { };
  };

  config = mkIf (allPersistentStoragePaths != { })
    (mkMerge [
      {
        fileSystems = mkIf (dirMounts != [ ]) bindMounts;
        # So the mounts still make it into a VM built from `system.build.vm`
        virtualisation.fileSystems = mkIf (dirMounts != [ ]) bindMounts;

        systemd.mounts = map
          (m: mkBindMountUnit "/" m // {
            wantedBy = [ "local-fs.target" ];
            before = [ "local-fs.target" ];
          })
          fileMounts;

        system.activationScripts =
          let
            # Script to create directories in persistent and ephemeral
            # storage. The directory structure's mode and ownership mirror
            # those of persistentStoragePath/dir.
            createDirectories = pkgs.runCommand "impermanence-create-directories" { buildInputs = [ pkgs.bash ]; } ''
              cp ${./create-directories.bash} $out
              patchShebangs $out
            '';

            mkDirWithPerms =
              { dirPath
              , persistentStoragePath
              , user
              , group
              , mode
              , enableDebugging
              , volatile
              , ...
              }:
              let
                args = [
                  persistentStoragePath
                  dirPath
                  user
                  group
                  mode
                  enableDebugging
                  volatile
                ];
              in
              ''
                ${createDirectories} ${escapeShellArgs args}
              '';

            # Build an activation script which creates all persistent
            # storage directories we want to bind mount.
            dirCreationScript =
              let
                # The parent directories of files.
                fileDirs = unique (catAttrs "parentDirectory" files);

                # All the directories actually listed by the user and the
                # parent directories of listed files.
                explicitDirs = directories ++ fileDirs;

                # Home directories have to be handled specially, since
                # they're at the permissions boundary where they
                # themselves should be owned by the user and have stricter
                # permissions than regular directories, whereas its parent
                # should be owned by root and have regular permissions.
                #
                # This simply collects all the home directories and sets
                # the appropriate permissions and ownership.
                homeDirs =
                  foldl'
                    (state: dir:
                      let
                        homeDir = {
                          directory = dir.home;
                          dirPath = dir.home;
                          home = null;
                          mode = "0700";
                          user = dir.user;
                          group = dir.group;
                          inherit defaultPerms;
                          inherit (dir) persistentStoragePath enableDebugging volatile;
                        };
                      in
                      if dir.home != null then
                        if !(elem homeDir state) then
                          state ++ [ homeDir ]
                        else
                          state
                      else
                        state
                    )
                    [ ]
                    explicitDirs;

                # Persistent storage directories. These need to be created
                # unless they're at the root of a filesystem.
                persistentStorageDirs =
                  foldl'
                    (state: dir:
                      let
                        persistentStorageDir = {
                          directory = dir.persistentStoragePath;
                          dirPath = dir.persistentStoragePath;
                          persistentStoragePath = "";
                          home = null;
                          inherit (dir) defaultPerms enableDebugging volatile;
                          inherit (dir.defaultPerms) user group mode;
                        };
                      in
                      if dir.home == null && !(elem persistentStorageDir state) then
                        state ++ [ persistentStorageDir ]
                      else
                        state
                    )
                    [ ]
                    (explicitDirs ++ homeDirs);

                # Generate entries for all parent directories of the
                # argument directories, listed in the order they need to
                # be created. The parent directories are assigned default
                # permissions.
                mkParentDirs = dirs:
                  let
                    # Create a new directory item from `dir`, the child
                    # directory item to inherit properties from and
                    # `path`, the parent directory path.
                    mkParent = dir: path: {
                      directory = path;
                      dirPath =
                        if dir.home != null then
                          concatPaths [ dir.home path ]
                        else
                          path;
                      inherit (dir) persistentStoragePath home enableDebugging volatile;
                      inherit (dir.defaultPerms) user group mode;
                    };
                    # Create new directory items for all parent
                    # directories of a directory.
                    mkParents = dir:
                      map (mkParent dir) (parentsOf dir.directory);
                  in
                  unique (flatten (map mkParents dirs));

                persistentStorageDirParents = mkParentDirs persistentStorageDirs;

                # Parent directories of home folders. This is usually only
                # /home, unless the user's home is in a non-standard
                # location.
                homeDirParents = mkParentDirs homeDirs;

                # Parent directories of all explicitly listed directories.
                parentDirs = mkParentDirs explicitDirs;

                # All directories in the order they should be created.
                allDirs =
                  persistentStorageDirParents
                  ++ persistentStorageDirs
                  ++ homeDirParents
                  ++ homeDirs
                  ++ parentDirs
                  ++ explicitDirs;
              in
              pkgs.writeShellScript "impermanence-run-create-directories" ''
                _status=0
                trap "_status=1" ERR
                ${concatMapStrings mkDirWithPerms allDirs}
                exit $_status
              '';

            createFile = pkgs.runCommand "impermanence-create-file" { buildInputs = [ pkgs.bash ]; } ''
              cp ${./create-file.bash} $out
              patchShebangs $out
            '';

            # A file is owned by the owner of the directory it is
            # placed in: the user for files in a home directory, root
            # otherwise.
            mkFile = { filePath, persistentStoragePath, parentDirectory, enableDebugging, volatile, ... }:
              ''
                ${createFile} ${escapeShellArgs [
                  persistentStoragePath
                  filePath
                  parentDirectory.user
                  parentDirectory.group
                  enableDebugging
                  volatile
                ]}
              '';

            # Build an activation script which creates all persistent
            # storage files we want to bind mount that don't exist yet.
            fileCreationScript =
              pkgs.writeShellScript "impermanence-run-create-files" ''
                _status=0
                trap "_status=1" ERR
                ${concatMapStrings mkFile (filter (f: f.createIfMissing) files)}
                exit $_status
              '';
          in
          {
            "createPersistentStorageDirs" = {
              deps = [ "users" "groups" ];
              text = "${dirCreationScript}";
            };
            "createPersistentStorageFiles" = {
              deps = [ "createPersistentStorageDirs" ];
              text = "${fileCreationScript}";
            };
          };

        # Create the mountpoints of directories marked as needed for boot
        # which are also persisted. For this to work, it has to run at
        # early boot, before NixOS' filesystem mounting runs. Without
        # this, initial boot fails when for example /var/lib/nixos is
        # persisted but not created in persistent storage.
        boot.initrd =
          let
            neededForBootFs = catAttrs "mountPoint" (filter fsNeededForBoot (attrValues config.fileSystems));
            # Compare normalised paths: mount points have no trailing
            # slash, while dirPath keeps whatever the user wrote, and a
            # mismatch silently skipped creating the directory.
            neededForBootDirs = filter (dir: elem (concatPaths [ "/" dir.dirPath ]) neededForBootFs) directories;
            getDevice = fs:
              if fs.device != null then
                fs.device
              else if fs.label != null then
                "/dev/disk/by-label/${fs.label}"
              else
                "none";
            mkMount = fs:
              let
                mountPoint = concatPaths [ "/persist-tmp-mnt" fs.mountPoint ];
                device = getDevice fs;
                options = filter (o: (builtins.match "(x-.*\.mount)" o) == null) fs.options;
                optionsFlag = optionalString (options != [ ]) ("-o " + escapeShellArg (concatStringsSep "," options));
              in
              ''
                mkdir -p ${escapeShellArg mountPoint}
                mount -t ${escapeShellArgs [ fs.fsType device mountPoint ]} ${optionsFlag}
              '';
            # A directory created here is never revisited by
            # create-directories.bash, which only applies its owner and
            # mode to directories that don't exist yet. Without applying
            # them here, such a directory stays root:root 0755 regardless
            # of what was declared, e.g. a persisted home directory that
            # its user can then no longer create files in. Existing
            # directories keep the permissions they have.
            # Names must be resolvable in the initrd; numeric IDs always are.
            mkDir = { persistentStoragePath, dirPath, user, group, mode, ... }:
              let
                path = escapeShellArg (concatPaths [ "/persist-tmp-mnt" persistentStoragePath dirPath ]);
              in
              ''
                if [ ! -d ${path} ]; then
                  mkdir -p ${path}
                  chmod ${escapeShellArg mode} ${path}
                  chown ${escapeShellArg "${user}:${group}"} ${path}
                fi
              '';
            mkUnmount = fs: ''
              umount ${escapeShellArg (concatPaths [ "/persist-tmp-mnt" fs.mountPoint ])}
            '';
            fileSystems =
              let
                persistentStoragePaths = unique (catAttrs "persistentStoragePath" neededForBootDirs);
                # virtualisation.fileSystems is untyped outside VMs, so
                # its entries lack the mountPoint their name provides.
                all = mapAttrsToList (name: fs: fs // { mountPoint = fs.mountPoint or name; })
                  (config.fileSystems // config.virtualisation.fileSystems);
                # The file system a storage path lives on is the one
                # mounted at the longest prefix of it: a storage path is
                # often a directory or subvolume inside a mount (e.g.
                # /vol/acting inside /vol) rather than a mount point
                # itself. Matching mount points exactly found no file
                # system for such paths, so the directories were created
                # in the initrd's own tmpfs and lost.
                containingFileSystem = storagePath:
                  let
                    contains = fs:
                      fs.mountPoint == storagePath
                      || fs.mountPoint == "/"
                      || hasPrefix "${fs.mountPoint}/" storagePath;
                    candidates = filter contains all;
                    longer = a: b: if stringLength b.mountPoint > stringLength a.mountPoint then b else a;
                  in
                  optional (candidates != [ ]) (foldl' longer (head candidates) candidates);
              in
              unique (concatMap containingFileSystem persistentStoragePaths);
            deviceUnits = unique
              (concatMap
                (fs:
                  # If the device path starts with “dev” or “sys”,
                  # it's a real device and should have an associated
                  # .device unit. If not, it's probably either a
                  # temporary file system lacking a backing device, a
                  # ZFS pool or a bind mount.
                  let
                    device = getDevice fs;
                  in
                  if elem (head (splitPath [ device ])) [ "dev" "sys" ] then
                    [ "${escapeSystemdPath device}.device" ]
                  else if device == "none" || device == fs.fsType then
                    [ ]
                  else if fs.fsType == "zfs" then
                    [ "zfs-import.target" ]
                  else
                    [ "${escapeSystemdPath device}.mount" ])
                fileSystems);
            createNeededForBootDirs = ''
              ${concatMapStrings mkMount fileSystems}
              ${concatMapStrings mkDir neededForBootDirs}
              ${concatMapStrings mkUnmount fileSystems}
            '';
          in
          {
            systemd.mounts = map mkInitrdBindMount (filter hasInitrdMountUnit persistMounts);
            systemd.services = {
              create-needed-for-boot-dirs = {
                wantedBy = [ "initrd-root-device.target" ];
                requires = deviceUnits;
                after = deviceUnits;
                before = [ "sysroot.mount" ];
                serviceConfig.Type = "oneshot";
                unitConfig.DefaultDependencies = false;
                script = createNeededForBootDirs;
              };
            };
          };
      }

      # Work around an issue with persisting /etc/machine-id where the
      # systemd-machine-id-commit.service unit fails if the final
      # /etc/machine-id is bind mounted from persistent storage. For
      # more details, see
      # https://github.com/nix-community/impermanence/issues/229 and
      # https://github.com/nix-community/impermanence/pull/242
      (mkIf (any (f: f == "/etc/machine-id") (catAttrs "filePath" files)) {
        boot.initrd.systemd.suppressedUnits = [ "systemd-machine-id-commit.service" ];
        systemd.services.systemd-machine-id-commit.unitConfig.ConditionFirstBoot = true;
      })

      # Assertions and warnings
      {
        assertions =
          let
            markedNeededForBoot = cond: fs:
              if config.fileSystems ? ${fs} then
                config.fileSystems.${fs}.neededForBoot == cond
              else
                cond;
            persistentStoragePaths = attrNames cfg;
            usersPerPath = allPersistentStoragePaths.users;
            homeDirOffenders =
              filterAttrs
                (n: v: (v.home != config.users.users.${n}.home));
          in
          [
            {
              # Persisted paths that must be in place before systemd
              # starts on the real root (e.g. /etc/machine-id) are
              # mounted by initrd mount units, which scripted stage 1
              # does not run; in stage 2 they would be mounted too late.
              assertion = !scriptedStage1;
              message = ''
                environment.persistence:
                    Requires systemd in stage 1; set
                    boot.initrd.systemd.enable = true (the default since
                    NixOS 26.05).
              '';
            }
            {
              # Assert that all persistent storage volumes we use are
              # marked with neededForBoot.
              assertion = all (markedNeededForBoot true) persistentStoragePaths;
              message =
                let
                  offenders = filter (markedNeededForBoot false) persistentStoragePaths;
                in
                ''
                  environment.persistence:
                      All filesystems used for persistent storage must
                      have the flag neededForBoot set to true.

                      Please fix or remove the following paths:
                        ${concatStringsSep "\n      " offenders}
                '';
            }
            {
              assertion = all (users: (homeDirOffenders users) == { }) usersPerPath;
              message =
                let
                  offendersPerPath = filter (users: (homeDirOffenders users) != { }) usersPerPath;
                  offendersText =
                    concatMapStringsSep
                      "\n      "
                      (offenders:
                        concatMapStringsSep
                          "\n      "
                          (n: "${n}: ${offenders.${n}.home} != ${config.users.users.${n}.home}")
                          (attrNames offenders))
                      offendersPerPath;
                in
                ''
                  environment.persistence:
                      Users and home doesn't match:
                        ${offendersText}

                      You probably want to set each
                      environment.persistence.<path>.users.<user>.home to
                      match the respective user's home directory as
                      defined by users.users.<user>.home.
                '';
            }
            {
              assertion = duplicates (catAttrs "filePath" files) == [ ];
              message =
                let
                  offenders = duplicates (catAttrs "filePath" files);
                in
                ''
                  environment.persistence:
                      The following files were specified two or more
                      times:
                        ${concatStringsSep "\n      " offenders}
                '';
            }
            {
              assertion = duplicates (catAttrs "dirPath" directories) == [ ];
              message =
                let
                  offenders = duplicates (catAttrs "dirPath" directories);
                in
                ''
                  environment.persistence:
                      The following directories were specified two or more
                      times:
                        ${concatStringsSep "\n      " offenders}
                '';
            }
          ];

        warnings =
          let
            usersWithoutUid = attrNames (filterAttrs (n: u: u.uid == null) config.users.users);
            groupsWithoutGid = attrNames (filterAttrs (n: g: g.gid == null) config.users.groups);
            varLibNixosPersistent =
              let
                varDirs = parentsOf "/var/lib/nixos" ++ [ "/var/lib/nixos" ];
                persistedDirs = catAttrs "dirPath" directories;
                mountedDirs = catAttrs "mountPoint" (attrValues config.fileSystems);
                persistedVarDirs = intersectLists varDirs persistedDirs;
                mountedVarDirs = intersectLists varDirs mountedDirs;
              in
              persistedVarDirs != [ ] || mountedVarDirs != [ ];
          in
          mkIf (any id allPersistentStoragePaths.enableWarnings)
            (mkMerge [
              (mkIf (!varLibNixosPersistent && (usersWithoutUid != [ ] || groupsWithoutGid != [ ])) [
                ''
                  environment.persistence:
                      Neither /var/lib/nixos nor any of its parents are
                      persisted. This means all users/groups without
                      specified uids/gids will have them reassigned on
                      reboot.
                      ${optionalString (usersWithoutUid != [ ]) ''
                      The following users are missing a uid:
                            ${concatStringsSep "\n      " usersWithoutUid}
                      ''}
                      ${optionalString (groupsWithoutGid != [ ]) ''
                      The following groups are missing a gid:
                            ${concatStringsSep "\n      " groupsWithoutGid}
                      ''}
                ''
              ])
            ]);
      }
    ]);

}
