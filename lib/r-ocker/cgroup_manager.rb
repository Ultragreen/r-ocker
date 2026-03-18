module Rocker
  module Implementations
  class CgroupManager
    CGROUP_ROOT = "/sys/fs/cgroup"
    
    def initialize(id, limits)
      @id           = id
      @limits       = limits
      @cgroup_name  = "container_#{@id[0..11]}"
      @cgroup_path  = File.join(CGROUP_ROOT, @cgroup_name)
    end
    
    # ─────────────────────────────────────────────
    #  Création du cgroup et application des limites
    # ─────────────────────────────────────────────
    def setup
      create_cgroup
      apply_memory_limit
      apply_cpu_limit
      apply_pids_limit
    end
    
    # ─────────────────────────────────────────────
    #  Ajouter un PID au cgroup
    #  Doit être appelé APRÈS spawn du container
    # ─────────────────────────────────────────────
    def add_process(pid)
      write_cgroup("cgroup.procs", pid.to_s)
    end
    
    # ─────────────────────────────────────────────
    #  Statistiques courantes
    # ─────────────────────────────────────────────
    def stats
      {
        memory_current: read_cgroup("memory.current").to_i,
        memory_max:     read_cgroup("memory.max").to_i,
        pids_current:   read_cgroup("pids.current").to_i,
        pids_max:       read_cgroup("pids.max").to_i,
        cpu_stat:       parse_cpu_stat
      }
    end
    
    # ─────────────────────────────────────────────
    #  Nettoyage du cgroup
    # ─────────────────────────────────────────────
    def cleanup
      return unless Dir.exist?(@cgroup_path)
      
      # Déplacer les processus restants vers le cgroup root
      procs = read_cgroup("cgroup.procs").split("\n")
      procs.each do |pid|
        File.write(
          File.join(CGROUP_ROOT, "cgroup.procs"),
          pid
        ) rescue nil
      end
      
      # Supprimer le cgroup (doit être vide)
      Dir.rmdir(@cgroup_path)
    rescue => e
      puts "  [cgroup] Cleanup: #{e.message}".yellow
    end
    
    private

    # ─────────────────────────────────────────────
    #  Créer le répertoire cgroup
    #  Sous cgroup v2, mkdir suffit à créer un cgroup
    # ─────────────────────────────────────────────
    def create_cgroup
      FileUtils.mkdir_p(@cgroup_path)
      
      # Activer les contrôleurs nécessaires dans le cgroup parent
      # "+memory +cpu +pids" dans cgroup.subtree_control du parent
      enable_controllers
    end
    
    # ─────────────────────────────────────────────
    #  Active les contrôleurs cgroup v2
    #
    #  Cgroup v2 : les contrôleurs doivent être
    #  explicitement activés dans chaque niveau
    # ─────────────────────────────────────────────
    def enable_controllers
      subtree_control = File.join(CGROUP_ROOT, "cgroup.subtree_control")
      return unless File.exist?(subtree_control)
      
      current = File.read(subtree_control)
      
      controllers_to_enable = []
      controllers_to_enable << "+memory" unless current.include?("memory")
      controllers_to_enable << "+cpu"    unless current.include?("cpu")
      controllers_to_enable << "+pids"   unless current.include?("pids")
      
      unless controllers_to_enable.empty?
        File.write(subtree_control, controllers_to_enable.join(" "))
      end
    rescue => e
      puts "  [cgroup] Activation contrôleurs: #{e.message}".yellow
    end
    
    # ─────────────────────────────────────────────
    #  Limite mémoire
    #
    #  memory.max : limite stricte (OOM killer si dépassée)
    #  memory.swap.max : désactiver le swap
    # ─────────────────────────────────────────────
    def apply_memory_limit
      mem_bytes = @limits[:memory]
      return unless mem_bytes && mem_bytes > 0
      
      write_cgroup("memory.max",      mem_bytes.to_s)
      write_cgroup("memory.swap.max", "0")  # pas de swap
      
      # Optionnel : limite souple (notification avant OOM)
      soft_limit = (mem_bytes * 0.8).to_i
      write_cgroup("memory.high", soft_limit.to_s)
    rescue => e
      puts "  [cgroup] Limite mémoire: #{e.message}".yellow
    end

    # ─────────────────────────────────────────────
    #  Limite CPU
    #
    #  cpu.max format : "QUOTA PERIOD"
    #  Exemple : "50000 100000" = 50ms/100ms = 50% d'1 CPU
    #
    #  cpu = 0.5  → "50000 100000"
    #  cpu = 1.0  → "100000 100000"
    #  cpu = 0.25 → "25000 100000"
    # ─────────────────────────────────────────────
    def apply_cpu_limit
      cpu_ratio = @limits[:cpu]
      return unless cpu_ratio && cpu_ratio > 0
      
      period = 100_000  # 100ms en microsecondes
      quota  = (period * cpu_ratio).to_i
      
      write_cgroup("cpu.max", "#{quota} #{period}")
    rescue => e
      puts "  [cgroup] Limite CPU: #{e.message}".yellow
    end
    
    # ─────────────────────────────────────────────
    #  Limite nombre de processus/threads
    #  Protège contre les fork bombs
    # ─────────────────────────────────────────────
    def apply_pids_limit
      max_pids = @limits[:max_pids]
      return unless max_pids && max_pids > 0
      
      write_cgroup("pids.max", max_pids.to_s)
    rescue => e
      puts "  [cgroup] Limite PIDs: #{e.message}".yellow
    end
    
    def parse_cpu_stat
      stat = read_cgroup("cpu.stat")
      {
        usage_usec:  stat.match(/usage_usec (\d+)/)&.captures&.first.to_i,
        system_usec: stat.match(/system_usec (\d+)/)&.captures&.first.to_i,
        user_usec:   stat.match(/user_usec (\d+)/)&.captures&.first.to_i
      }
    end
    
    def write_cgroup(file, value)
      path = File.join(@cgroup_path, file)
      File.write(path, value) if File.exist?(File.dirname(path))
    end
    
    def read_cgroup(file)
      path = File.join(@cgroup_path, file)
      File.exist?(path) ? File.read(path).strip : "0"
    end
  end
  
  end
end
