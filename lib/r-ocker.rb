# frozen_string_literal: true

require "thor"
require "tty-table"
require "tty-spinner"
require "colorize"

require_relative "r-ocker/helpers"
require_relative "r-ocker/version"
require_relative "r-ocker/container"
require_relative "r-ocker/container_fs"
require_relative "r-ocker/cgroup_manager"
require_relative "r-ocker/network_manager"

Fixnum = ::Integer
Bignum = ::Integer


module Rocker
  class Error < StandardError; end



  
  
  
  
  # ─────────────────────────────────────────────
  #  Constants 
  # ─────────────────────────────────────────────
  CONTAINERS_DIR = "/tmp/r-ocker"
  IMAGES_DIR     = File.join(CONTAINERS_DIR, "images")
  RUNS_DIR       = File.join(CONTAINERS_DIR, "runs")
  STATE_FILE     = File.join(CONTAINERS_DIR, "state.json")
  
  class CLI < Thor
    include Rocker::Helpers
    include Rocker::Implementations
    
    class_option :debug,
                 type:    :boolean,
                 default: false,
                 aliases: "-d",
                 desc:    "Debug verbose Mode"

    class_option :no_color,
                 type:    :boolean,
                 default: false,
                 desc:    "Deactivate colors"

    # ────────────────────────────────────────────────────────
    #  SETUP
    # ────────────────────────────────────────────────────────
    desc "setup", "Initialising environment (folder, check)"
    method_option :force,
                  type:    :boolean,
                  default: false,
                  aliases: "-f",
                  desc:    "Force reinitialisation"

    def setup
      banner("Environment Setup")
      check_root!

      spinner = TTY::Spinner.new(
        "[:spinner] :title",
        format: :dots,
        success_mark: "✓".green,
        error_mark:   "✗".red
      )

      steps = {
        "System dependencies check" => -> { check_dependencies },
        "Folders creation/check"    => -> { create_directories },
        "OverlayFS check"           => -> { check_overlayfs },
        "Cgroups v2 check"          => -> { check_cgroups },
        "State initialisation"      => -> { init_state }
      }

      steps.each do |title, action|
        spinner.update(title: title)
        spinner.auto_spin

        begin
          action.call
          spinner.success("#{title}")
        rescue => e
          spinner.error("#{title} → #{e.message}".red)
          exit(1) unless options[:force]
        end
      end

      puts "\n#{"Setup finished !".green.bold}"
      puts "Use: sudo|rvmsudo rocker pull alpine_(x86|arm)"
    end

    # ────────────────────────────────────────────────────────
    #  PULL
    # ────────────────────────────────────────────────────────
    desc "pull IMAGE", "Download image (alpine_arm, ubuntu_amd, alpine_x86)"

    def pull(image)
      banner("PULL IMAGE : #{image}")
      check_root!

      image_path = File.join(IMAGES_DIR, image)

      if Dir.exist?(image_path) && !options[:force]
        puts "  Image #{image.cyan} already here.".yellow
        puts "  Use --force for re-download"
        return
      end

      urls = image_urls(image)
      unless urls
        puts "Unkwown image : #{image}".red
        puts "Availables images : alpine_x86, ubuntu_amd, alpine_arm"
        exit(1)
      end

      spinner = TTY::Spinner.new(
        "[:spinner] :title",
        format: :bouncing_ball
      )

      FileUtils.mkdir_p(image_path)

      spinner.update(title: "Downloading #{image}")
      spinner.auto_spin

      begin
        system("wget -q #{urls[:url]} -O /tmp/#{image}.tar.gz")
        system("tar xzf /tmp/#{image}.tar.gz -C #{image_path}")
        FileUtils.rm_f("/tmp/#{image}.tar.gz")

        save_image_metadata(image, image_path)
        spinner.success("Image #{image} ready")

        print_image_info(image, image_path)
      rescue => e
        spinner.error("Failed : #{e.message}")
        exit(1)
      end
    end

    # ────────────────────────────────────────────────────────
    #  RUN
    # ────────────────────────────────────────────────────────
    desc "start IMAGE [COMMAND]", "start a container"

    method_option :name,
                  type:    :string,
                  aliases: "-n",
                  desc:    "Name of the container (generated if missing)"

    method_option :memory,
                  type:    :string,
                  default: "256m",
                  aliases: "-m",
                  desc:    "Memory limite (ex: 256m, 1g)"

    method_option :cpu,
                  type:    :numeric,
                  default: 0.5,
                  aliases: "-c",
                  desc:    "CPU Limit (0.0-1.0, ex: 0.5 = 50%)"

    method_option :max_pids,
                  type:    :numeric,
                  default: 50,
                  desc:    "Maximum processus number"

    method_option :network,
                  type:    :boolean,
                  default: true,
                  desc:    "Activate network"

    method_option :volume,
                  type:    :array,
                  aliases: "-v",
                  desc:    "Volumes (format: /host:/container)"

    method_option :env,
                  type:    :array,
                  aliases: "-e",
                  desc:    "Environment variables (KEY=VALUE)"

    def start(image, *command)
      banner("STARTING  CONTAINER")
      check_root!

      image_path = File.join(IMAGES_DIR, image)
      unless Dir.exist?(image_path)
        puts "Image #{image.cyan} not found.".red
        puts "Run before : sudo|rvmsudo rocker pull #{image}"
        exit(1)
      end

      container_id   = generate_id
      container_name = options[:name] || "container_#{container_id[0..7]}"
      command        = ["/bin/sh"] if command.empty?

      puts "  ID      : #{container_id[0..11].cyan}"
      puts "  Name    : #{container_name.cyan}"
      puts "  Image   : #{image.cyan}"
      puts "  Command : #{command.join(" ").cyan}"
      puts "  Memory  : #{options[:memory].cyan}"
      puts "  CPU     : #{(options[:cpu] * 100).to_i}%".cyan
      puts "  Network : #{options[:network] ? "oui".green : "non".yellow}"
      puts ""

      limits = {
        memory:   parse_memory(options[:memory]),
        cpu:      options[:cpu],
        max_pids: options[:max_pids]
      }

      volumes = parse_volumes(options[:volume] || [])
      env     = parse_env(options[:env] || [])

      begin 
        container = Container.new(
          id:         container_id,
          name:       container_name,
          image:      image,
          image_path: image_path,
          command:    command,
          limits:     limits,
          network:    options[:network],
          volumes:    volumes,
          env:        env,
          debug:      options[:debug]
        )
        container.run

      # rescue Interrupt
      #   puts "\n  Container stopped by user".yellow
      #   update_container(id: container.id, status: 'stopped' )
      # rescue => e
      #   update_container(id: container.id, status: 'error')
      #   puts "  Error : #{e.message}".red
      #   puts e.backtrace.join("\n").red if options[:debug]
      end
    end

    # ────────────────────────────────────────────────────────
    #  PS (liste des containers)
    # ────────────────────────────────────────────────────────
    desc "ps", "Active containers list"
    method_option :all,
                  type:    :boolean,
                  default: false,
                  aliases: "-a",
                  desc:    "Include stopped containers"

    def ps
      banner("CONTAINERS")
      state = load_state

      containers = state["containers"] || {}
      containers = containers.reject { |_, c| c["status"] == "stopped" } unless options[:all]

      if containers.empty?
        puts "  No container#{options[:all] ? "" : " actif"}".yellow
        return
      end

      table = TTY::Table.new(
        header: [
          "ID".bold,
          "NAME".bold,
          "IMAGE".bold,
          "STATUS".bold,
          "PID".bold,
          "MEMORY".bold,
          "CPU".bold,
          "NETWORK".bold
        ],
        rows: containers.map do |id, c|
          status_colored = case c["status"]
                           when "running" then "running".green
                           when "stopped" then "stopped".red
                           else c["status"].yellow
                           end
          [
            id[0..11].cyan,
            c["name"],
            c["image"],
            status_colored,
            c["pid"] || "-",
            c["memory"] || "-",
            c["cpu"] || "-",
            c["network"] ? "oui".green : "non".yellow
          ]
        end
      )

      puts table.render(:unicode, padding: [0, 1])
    end

    # ────────────────────────────────────────────────────────
    #  EXEC
    # ────────────────────────────────────────────────────────
    desc "exec ID COMMAND", "Execute a command in an active container"

    method_option :interactive,
                  type:    :boolean,
                  default: true,
                  aliases: "-i",
                  desc:    "Interactive mode"

    def exec(container_id, *command)
      banner("EXEC IN CONTAINER")
      check_root!

      state     = load_state
      container = find_container(state, container_id)

      unless container
        puts "Container #{container_id} not foubnd".red
        exit(1)
      end

      pid = container["pid"]
      unless pid
        puts "Container inactive (no PID)".red
        exit(1)
      end

      cmd = command.join(" ")
      puts "  → Execution in PID #{pid} namespace : #{cmd.cyan}"

      nsenter_cmd = [
        "nsenter",
        "--target #{pid+2}",
        "--mount",
        "--uts",
        "--ipc",
        "--pid",
        "--",
        cmd
      ].join(" ")

      system(nsenter_cmd)
    end

    # ────────────────────────────────────────────────────────
    #  STOP
    # ────────────────────────────────────────────────────────
    desc "stop ID", "Stop container by ID"
    method_option :force,
                  type:    :boolean,
                  default: false,
                  aliases: "-f",
                  desc:    "SIGKILL in place of SIGTERM"

    def stop(container_id)
      banner("STOP CONTAINER")
      check_root!

      state     = load_state
      container = find_container(state, container_id)

      unless container
        puts "Container #{container_id} not_found".red
        exit(1)
      end

      pid    = container["pid"].to_i
      signal = options[:force] ? "KILL" : "TERM"

      puts "  SIG#{signal} send to process PID #{pid}..."

      begin
        Process.kill(signal, pid)
        puts "  Container #{container_id[0..11].cyan} stopped".green
      rescue Errno::ESRCH
        puts "  Processus already down".yellow
      rescue => e
        puts "  Error : #{e.message}".red
      end
    end

    # ────────────────────────────────────────────────────────
    #  STATS
    # ────────────────────────────────────────────────────────
    desc "stats ID", "Display container stats (memory, CPU, PIDs)"
    method_option :watch,
                  type:    :boolean,
                  default: false,
                  aliases: "-w",
                  desc:    "Watch Mode"

    def stats(container_id)
      banner("STATS OF CONTAINER")
      check_root!

      state     = load_state
      container = find_container(state, container_id)

      unless container
        puts "Container #{container_id} not found".red
        exit(1)
      end

      cgroup_path = "/sys/fs/cgroup/#{container["cgroup_name"]}"

      unless Dir.exist?(cgroup_path)
        puts "  Cgroup not found : #{cgroup_path}".red
        exit(1)
      end

      loop do
        print "\033[H\033[2J" if options[:watch]  # clear screen

        mem_current = read_cgroup(cgroup_path, "memory.current").to_i
        mem_max     = read_cgroup(cgroup_path, "memory.max").to_i
        pids_cur    = read_cgroup(cgroup_path, "pids.current").to_i
        pids_max    = read_cgroup(cgroup_path, "pids.max").to_i
        cpu_stat    = parse_cpu_stat(cgroup_path)

        mem_pct = mem_max > 0 ? ((mem_current.to_f / mem_max) * 100).round(1) : 0

        table = TTY::Table.new(
          header: ["Metric".bold, "Value".bold, "Limit".bold, "Usage".bold],
          rows: [
            ["Memory",
             format_bytes(mem_current).cyan,
             format_bytes(mem_max),
             progress_bar(mem_pct)],
            ["PIDs",
             pids_cur.to_s.cyan,
             pids_max.to_s,
             progress_bar((pids_cur.to_f / pids_max * 100).round(1))],
            ["CPU usage_usec",
             cpu_stat[:usage].to_s.cyan,
             "-",
             "-"],
            ["CPU system_usec",
             cpu_stat[:system].to_s.cyan,
             "-",
             "-"]
          ]
        )

        puts "  Container : #{container["name"].cyan}"
        puts "  CGroup    : #{cgroup_path}"
        puts ""
        puts table.render(:unicode, padding: [0, 1])
        puts "\n  Update at : #{Time.now.strftime("%H:%M:%S")}".yellow if options[:watch]

        break unless options[:watch]
        sleep(2)
      end
    end

    # ────────────────────────────────────────────────────────
    #  IMAGES
    # ────────────────────────────────────────────────────────
    desc "images", "Liste availables images" 

    def images
      banner("AVAILABLES IMAGES")

      state  = load_state
      images = state["images"] || {}
      
      if images.empty?
        puts "  No image downloaded".yellow
        puts "  Use : sudo|rvmsudo rocker pull alpine_(arm|x86)"
        return
      end

      table = TTY::Table.new(
        header: ["NAME".bold, "SIZE".bold, "PATH".bold],
        rows: images.map do |name, meta|
          size = dir_size(meta["path"])
          [name.cyan, format_bytes(size), meta["path"]]
        end
      )
      puts table.render(:unicode, padding: [0, 1])
    end

    # ────────────────────────────────────────────────────────
    #  INSPECT
    # ────────────────────────────────────────────────────────
    desc "inspect ID", "Dsiplay details for container"

    def inspect(container_id)
      banner("INSPECT CONTAINER")

      state     = load_state
      container = find_container(state, container_id)

      unless container
        puts "Container #{container_id} not found".red
        exit(1)
      end

      puts JSON.pretty_generate(container)
        .gsub(/"(\w+)":/, "\"\\1\":".cyan)
    end

    # ────────────────────────────────────────────────────────
    #  CLEAN
    # ────────────────────────────────────────────────────────
    desc "clean", "Delete stopped containersa and temporary fles"
    method_option :all,
                  type:    :boolean,
                  default: false,
                  aliases: "-a",
                  desc:    "Delete images also"

    def clean
      banner("NETTOYAGE")
      check_root!
      check_sanity!
      cleaned = 0

      Dir.glob("#{RUNS_DIR}/*").each do |run_dir|
        spinner = TTY::Spinner.new(
          "[:spinner] Deleting #{File.basename(run_dir)}",
          format: :dots
        )
        spinner.auto_spin

        begin
          %w[dev/pts dev proc sys tmp].each do |mnt|
            path = "#{run_dir}/rootfs/#{mnt}"
            system("umount -l #{path} 2>/dev/null")
          end
          system("umount -l #{run_dir}/rootfs 2>/dev/null")
          FileUtils.rm_rf(run_dir)
          spinner.success
          cleaned += 1
        rescue => e
          spinner.error(e.message)
        end
      end

      if options[:all]
        puts "\n  Cleaning images...".yellow
        FileUtils.rm_rf(IMAGES_DIR)
        FileUtils.mkdir_p(IMAGES_DIR)
      end

      init_state
      puts "\n  #{cleaned} container(s) cleaned".green
    end

    # ────────────────────────────────────────────────────────
    #  VERSION
    # ────────────────────────────────────────────────────────
    desc "version", "Display version"
    def version
      puts "Rocker #{Rocker::VERSION}".cyan
      puts "Ruby #{RUBY_VERSION} / #{RUBY_PLATFORM}"
    end

    def self.exit_on_failure?
      true
    end


  end
end

