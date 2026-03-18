# lib/container_fs.rb
require "fileutils"
module Rocker
  module Implementations
  class ContainerFS
    attr_reader :rootfs
    
    def initialize(id, image_path, run_dir, volumes = [])
      @id         = id
      @image_path = image_path
      @run_dir    = run_dir
      @volumes    = volumes
      
      # OverlayFS : structure
      # ├── lower/   → image de base (read-only)
      # ├── upper/   → modifications du container (read-write)
      # ├── work/    → répertoire de travail overlayfs (obligatoire)
      # └── rootfs/  → point de montage final (merged)
      @lower_dir  = File.join(@run_dir, "lower")
      @upper_dir  = File.join(@run_dir, "upper")
      @work_dir   = File.join(@run_dir, "work")
      @rootfs     = File.join(@run_dir, "rootfs")
    end
    
  # ─────────────────────────────────────────────
    #  Setup complet du filesystem
    # ─────────────────────────────────────────────
    def setup
      create_directories
      setup_overlay
      setup_special_fs
      setup_volumes
      write_container_config
    end
    
    # ─────────────────────────────────────────────
    #  Nettoyage dans l'ordre inverse
    # ─────────────────────────────────────────────
    def cleanup
      unmount_special_fs
      unmount_overlay
      cleanup_run_dir
    end
    
    private
    
    # ─────────────────────────────────────────────
    #  Création des répertoires nécessaires
    # ─────────────────────────────────────────────
    def create_directories
      [@lower_dir, @upper_dir, @work_dir, @rootfs].each do |dir|
        FileUtils.mkdir_p(dir)
      end
      
      # Répertoires obligatoires dans le rootfs upper
      # (seront vides au départ, overlayfs les fusionnera avec lower)
      %w[proc sys dev dev/pts tmp run].each do |dir|
        FileUtils.mkdir_p(File.join(@upper_dir, dir))
      end
    end
    
    # ─────────────────────────────────────────────
    #  Montage OverlayFS
    #
    #  overlay -t overlay \
    #    -o lowerdir=/images/alpine,  ← image RO
    #       upperdir=/runs/ID/upper,  ← couche RW du container
    #       workdir=/runs/ID/work     ← requis par overlayfs
    #    /runs/ID/rootfs              ← vue fusionnée
    # ─────────────────────────────────────────────
    def setup_overlay
      cmd = [
        "mount -t overlay overlay ",
        "-o lowerdir=#{@image_path}",
        ",upperdir=#{@upper_dir}",
        ",workdir=#{@work_dir}",
        " #{@rootfs}"
      ].join("")
      
      run_cmd!(cmd, "Montage OverlayFS échoué")
    end
    
    # ─────────────────────────────────────────────
    #  Montage des filesystems spéciaux
    #  Ces montages sont nécessaires pour que les
    #  outils standard fonctionnent dans le container
    # ─────────────────────────────────────────────
    def setup_special_fs
      mounts = [
        # type      device    target           options
        ["proc",    "proc",   "proc",          ""],
        ["sysfs",   "sysfs",  "sys",           ""],
        ["tmpfs",   "tmpfs",  "tmp",           "-o size=64m"],
        ["tmpfs",   "tmpfs",  "run",           "-o size=16m"],
        ["devtmpfs","devtmpfs","dev",          ""],
        ["devpts",  "devpts", "dev/pts",       "-o gid=5,mode=620"]
      ]
      
      mounts.each do |type, device, target, opts|
        target_path = File.join(@rootfs, target)
        FileUtils.mkdir_p(target_path)
        
        cmd = "mount -t #{type} #{opts} #{device} #{target_path}"
        run_cmd!(cmd, "Montage #{type} échoué")
      end
      
      # Créer les devices de base si devtmpfs indisponible
      setup_basic_devices
    end
    
    # ─────────────────────────────────────────────
    #  Devices de base dans /dev
    #  Nécessaires si devtmpfs n'est pas disponible
    # ─────────────────────────────────────────────
    def setup_basic_devices
      dev_dir = File.join(@rootfs, "dev")
      
      devices = [
        # nom        type  major  minor  perms
        ["null",     "c",  1,     3,     "666"],
        ["zero",     "c",  1,     5,     "666"],
        ["random",   "c",  1,     8,     "444"],
        ["urandom",  "c",  1,     9,     "444"],
        ["tty",      "c",  5,     0,     "666"],
        ["console",  "c",  5,     1,     "600"],
        ["full",     "c",  1,     7,     "666"]
      ]
      
      devices.each do |name, type, major, minor, perms|
        path = File.join(dev_dir, name)
        next if File.exist?(path)
        system("mknod #{path} #{type} #{major} #{minor} 2>/dev/null")
        system("chmod #{perms} #{path} 2>/dev/null")
      end
      
      # Liens symboliques standards
      symlinks = {
        "/proc/self/fd"   => File.join(dev_dir, "fd"),
        "/proc/self/fd/0" => File.join(dev_dir, "stdin"),
        "/proc/self/fd/1" => File.join(dev_dir, "stdout"),
        "/proc/self/fd/2" => File.join(dev_dir, "stderr")
      }
      
      symlinks.each do |target, link|
        FileUtils.ln_sf(target, link) unless File.exist?(link)
      end
    end
    
    # ─────────────────────────────────────────────
    #  Bind-mount des volumes
    #  Ex: { host: "/data", container: "/mnt/data" }
    # ─────────────────────────────────────────────
    def setup_volumes
      @volumes.each do |vol|
        host_path      = vol[:host]
        container_path = File.join(@rootfs, vol[:container])
        
        unless File.exist?(host_path)
          puts "  [fs] Volume hôte introuvable: #{host_path}".yellow
          next
        end
        
        FileUtils.mkdir_p(container_path)
        
        cmd = "mount --bind #{host_path} #{container_path}"
        run_cmd!(cmd, "Bind mount #{host_path} échoué")
        
        puts "  [fs] Volume monté: #{host_path} → #{vol[:container]}"
      end
    end
    
    # ─────────────────────────────────────────────
    #  Fichiers de configuration du container
    # ─────────────────────────────────────────────
    def write_container_config
      # /etc/hostname
      File.write(
        File.join(@rootfs, "etc", "hostname"),
        "container-#{@id[0..7]}\n"
      )
      
      # /etc/hosts
      File.write(
        File.join(@rootfs, "etc", "hosts"),
          "127.0.0.1   localhost\n" \
          "127.0.0.1   container-#{@id[0..7]}\n" \
          "::1         localhost ip6-localhost ip6-loopback\n"
      ) 
      
      # /etc/resolv.conf — utilise les DNS de Cloudflare/Google
      File.write(
        File.join(@rootfs, "etc", "resolv.conf"),
        "nameserver 1.1.1.1\n" \
        "nameserver 8.8.8.8\n" \
        "options ndots:1\n"
      ) 
      
    end
    
    # ─────────────────────────────────────────────
    #  Démontage dans l'ordre inverse du montage
    # ─────────────────────────────────────────────
    def unmount_special_fs
      # Ordre inverse important !
      %w[dev/pts dev/shm proc sys tmp run].each do |mnt|
        path = File.join(@rootfs, mnt)
        system("umount -l #{path} 2>/dev/null")
      end
      
      # Démonter les volumes bind
      @volumes.each do |vol|
        path = File.join(@rootfs, vol[:container])
        system("umount -l #{path} 2>/dev/null")
      end
      
      # Démonter /dev en dernier
      system("umount -l #{File.join(@rootfs, "dev")} 2>/dev/null")
    end
    
    def unmount_overlay
      system("umount -l #{@rootfs} 2>/dev/null")
    end
    
    def cleanup_run_dir
      # On attend un peu que les processus libèrent les fds
      sleep(0.5)
      FileUtils.rm_rf(@run_dir)
    rescue => e
      puts "  [fs] Cleanup partiel: #{e.message}".yellow
    end
    
    # ─────────────────────────────────────────────
    #  Helper : exécuter une commande système
    # ─────────────────────────────────────────────
    def run_cmd!(cmd, error_msg)
      unless system(cmd)
        raise Rocker::Error, "#{error_msg}\n  CMD: #{cmd}"
      end
    end
  end
end
end
