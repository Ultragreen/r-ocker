module Rocker
  module Helpers
    def banner(title)
      return if options[:no_color]
      puts ""
      puts "╔══ #{title} ══╗".blue.bold
      puts ""
    end
    
    def check_root!
      return if Process.uid.zero?
      puts "Cette commande nécessite les droits root".red
      puts "Relancez avec: sudo ruby container.rb #{current_command_chain.join(" ")}"
      exit(1)
    end

    def check_sanity!
      result = []
      [CONTAINERS_DIR, IMAGES_DIR, RUNS_DIR].each do |dir|
        result.push dir unless File::exist? dir
      end
      return if result.empty?
      puts "Répertoire(s) manquant(s) :"
      result.each do |item|
        puts " - Répertoire : #{item}"
      end
      exit(1)
    end

    
    def check_dependencies
      %w[unshare chroot mount umount ip iptables nsenter].each do |cmd|
        raise "#{cmd} introuvable dans PATH" unless system("which #{cmd} > /dev/null 2>&1")
      end
    end
    
    def create_directories
      [CONTAINERS_DIR, IMAGES_DIR, RUNS_DIR].each do |dir|
        FileUtils.mkdir_p(dir)
      end
    end
    
    def check_overlayfs
      result = `grep overlay /proc/filesystems 2>/dev/null`
      raise "OverlayFS non disponible" if result.empty?
    end
    
    def check_cgroups
      raise "Cgroup v2 introuvable" unless Dir.exist?("/sys/fs/cgroup")
    end
    
    def init_state
      File.write(STATE_FILE, JSON.generate({ "containers" => {}, "images" => {} }))
    end
    
    def load_state
      return { "containers" => {}, "images" => {} } unless File.exist?(STATE_FILE)
      JSON.parse(File.read(STATE_FILE))
    end
    
    def save_state(state)
      File.write(STATE_FILE, JSON.pretty_generate(state))
    end

    def register_container(container)
      state = load_state
      state["containers"][container.id] = {
        "name"        => container.name,
        "image"       => container.image,
        "status"      => "created",
        "pid"         => container.pid,
        "memory"      => container.limits[:memory],
        "cpu"         => "#{(container.limits[:cpu] * 100).to_i}%",
        "network"     => container.network,
        "cgroup_name" => "container_#{container.id[0..11]}",
        "created_at"  => Time.now.to_s
      }
      save_state(state)
    end
    
    def update_container(id: , status: "created", pid: nil)
      state = load_state
      if state["containers"][id]
        state["containers"][id]["status"] = status
        state["containers"][id]["pid"] = pid if pid 
        state["containers"][id]["pid"] = nil if status == 'stopped'
      end
      save_state(state)
    end
    
    def find_container(state, partial_id)
      containers = state["containers"] || {}
      # cherche par ID complet ou partiel
      found = containers.find { |id, _| id.start_with?(partial_id) || id == partial_id }
      found ? found[1].merge("id" => found[0]) : nil
    end
    
    def save_image_metadata(name, path)
      state = load_state
      state["images"][name] = {
        "path"       => path,
        "created_at" => Time.now.to_s
      }
      save_state(state)
    end
    
    def generate_id
      require "securerandom"
      SecureRandom.hex(16)
    end
    
    def parse_memory(mem_str)
      case mem_str.downcase
      when /(\d+)g$/ then $1.to_i * 1024 * 1024 * 1024
      when /(\d+)m$/ then $1.to_i * 1024 * 1024
      when /(\d+)k$/ then $1.to_i * 1024
      else            mem_str.to_i
      end
    end
    
    def parse_volumes(vol_array)
      vol_array.map do |vol|
        host, container = vol.split(":")
        { host: host, container: container }
      end
    end
    
    def parse_env(env_array)
      env_array.map do |e|
        key, value = e.split("=", 2)
        { key: key, value: value }
      end
    end
    
    def format_bytes(bytes)
      return "∞" if bytes <= 0 || bytes > 1_000_000_000_000
      units = %w[B KB MB GB]
      exp   = (Math.log(bytes) / Math.log(1024)).to_i
      exp   = [exp, units.length - 1].min
      "%.1f %s" % [bytes.to_f / (1024**exp), units[exp]]
    end
    
    def progress_bar(pct, width: 20)
      pct   = [[pct, 0].max, 100].min
      filled = ((pct / 100.0) * width).round
      bar    = "█" * filled + "░" * (width - filled)
      color  = pct > 80 ? :red : pct > 60 ? :yellow : :green
      "[#{bar.colorize(color)}] #{pct}%"
    end
    
    def dir_size(path)
      return 0 unless Dir.exist?(path)
      `du -sb #{path} 2>/dev/null`.to_i
    end
    
    def read_cgroup(cgroup_path, file)
    path = "#{cgroup_path}/#{file}"
    File.exist?(path) ? File.read(path).strip : "0"
    end
    
    def parse_cpu_stat(cgroup_path)
      stat = read_cgroup(cgroup_path, "cpu.stat")
      {
        usage:  stat.match(/usage_usec (\d+)/)&.captures&.first.to_i,
        system: stat.match(/system_usec (\d+)/)&.captures&.first.to_i
      }
  end
    
    def print_image_info(name, path)
      size = dir_size(path)
      puts ""
      puts "  Image     : #{name.cyan}"
      puts "  Chemin    : #{path}"
      puts "  Taille    : #{format_bytes(size).green}"
    end
    
    def image_urls(image_label)
      urls = {
        "alpine_x86" => {
          url: "https://dl-cdn.alpinelinux.org/alpine/v3.18/releases/x86_64/alpine-minirootfs-3.18.0-x86_64.tar.gz"
        },
        "alpine_arm" => {
          url: "https://dl-cdn.alpinelinux.org/alpine/v3.18/releases/aarch64/alpine-minirootfs-3.18.0-aarch64.tar.gz"
	},
        "ubuntu_amd64" => {
          url: "https://cdimage.ubuntu.com/ubuntu-base/releases/22.04/release/ubuntu-base-22.04-base-amd64.tar.gz"
        }
      }
      urls[image_label]
    end
  end
end
