#!/usr/bin/env bash
# Bash Wrapped — a local mixtape of your command history.
# Parse the complete script before running it, including when piped to bash.
{
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    printf 'Bash Wrapped needs Bash 4.4 or newer.\n' >&2
    exit 1
fi

# Compare only short candidate names. At the first mismatch, skip one
# character on either side, replace one, or swap two adjacent characters.
_wrapped_one_edit() {
    local a=$1 b=$2 i=0
    (( ${#a} >= ${#b} - 1 && ${#a} <= ${#b} + 1 )) || return 1
    while [[ ${a:i:1} == "${b:i:1}" && -n ${a:i:1} ]]; do ((++i)); done
    if (( ${#a} > ${#b} )); then
        [[ ${a:i+1} == "${b:i}" ]]
    elif (( ${#a} < ${#b} )); then
        [[ ${a:i} == "${b:i+1}" ]]
    else
        (( i < ${#a} )) && [[ ${a:i+1} == "${b:i+1}" ||
            ${a:i} == "${b:i+1:1}${b:i:1}${b:i+2}" ]]
    fi
}

# Split only the leading simple pipeline. Leave an ambiguous suffix intact
# rather than interpreting a pipe inside a substitution, group or later list.
_wrapped_pipeline() {
    local text=$1 start=0 i ch quote='' next
    stages=()
    for ((i=0; i<${#text}; i++)); do
        ch=${text:i:1}
        if [[ $quote == "'" ]]; then
            [[ $ch == "'" ]] && quote=''
            continue
        fi
        if [[ $ch == '\' ]]; then ((++i)); continue; fi
        if [[ $quote == 'ansi' ]]; then
            [[ $ch == "'" ]] && quote=''
            continue
        fi
        next=${text:i+1:1}
        # Substitutions can introduce new quoting contexts even inside "...".
        [[ $ch == '`' || ( $ch == '$' && ( $next == '(' || $next == '{' || $next == '[' ) ) ]] && break
        if [[ $quote == '"' ]]; then
            [[ $ch == '"' ]] && quote=''
            continue
        fi
        case $ch in
            "'"|'"') quote=$ch ;;
            '$') if [[ $next == "'" ]]; then quote=ansi; ((++i)); fi ;;
            '#') [[ $i == 0 || ${text:i-1:1} == [[:blank:]\|\<\>] ]] && break ;;
            ';'|'&'|'('|')'|'{'|'}') break ;;
            '[') [[ $next == '[' ]] && break ;;
            '>') [[ $next == '|' ]] && ((++i)) ;;
            '|')
                [[ $next == '|' ]] && break
                stages+=("${text:start:i-start}")
                ((${#stages[@]} < 4)) || return 0
                [[ $next == '&' ]] && ((++i))
                start=$((i+1)) ;;
        esac
    done
    stages+=("${text:start}")
}

# Populate analyze's executable and cmd only for a validated literal name.
_wrapped_command() {
    while [[ $line =~ $assignment ]]; do
        line=${line#"${BASH_REMATCH[0]}"}
    done
    [[ $line =~ $command ]] || return 1
    executable=${BASH_REMATCH[1]}
    cmd=${executable##*/}
    [[ $cmd =~ ^[a-zA-Z0-9_.+][a-zA-Z0-9_.+-]*$ && $cmd != .. ]]
}

# Skip only known sudo options with unambiguous arity. Never mistake a
# missing command, an option argument or a non-execution mode for a program.
_wrapped_sudo() {
    local option
    local value='^[a-zA-Z0-9_./+@:-]+$'
    line=${line#"$executable"}
    line=${line#"${line%%[![:blank:]]*}"}
    while [[ $line == -* ]]; do
        option=${line%%[[:blank:]]*}
        line=${line#"$option"}
        line=${line#"${line%%[![:blank:]]*}"}
        case $option in
            --) break ;;
            -u|-g|-h|-p|-C|-D|-R|-T|--user|--group|--host|--prompt|--chdir|--chroot|--command-timeout)
                [[ ${line%%[[:blank:]]*} =~ $value ]] || return 1
                line=${line#"${line%%[[:blank:]]*}"}
                line=${line#"${line%%[![:blank:]]*}"} ;;
            --user=*|--group=*) [[ ${option#*=} =~ $value ]] || return 1 ;;
            -u?*|-g?*) [[ ${option:2} =~ $value ]] || return 1 ;;
            --non-interactive|--preserve-env|--set-home|--stdin) ;;
            *) [[ $option =~ ^-[AbEHknPS]+$ ]] || return 1 ;;
        esac
    done
    request=$line
    _wrapped_command
}

# Count separators across the opener, beyond the four ranked stages. Skip
# quoted/escaped text, comments and redirections; never inspect heredoc data.
_wrapped_separators() {
    local text=$1 token prev='' plain='^[^;&|<>#"'\''`\\]+'
    local quoted="^('[^']*'|\"([^\"\\\\]|\\\\.)*\"|\`([^\`\\\\]|\\\\.)*\`)"
    while [[ $text == *['|;&']* ]]; do
        case $text in
            '"'*|"'"*|'`'*) [[ $text =~ $quoted ]] || break; token=${BASH_REMATCH[0]} ;;
            '\'*) token=${text:0:2} ;;
            '#'*) [[ $prev == [[:blank:]\;\|\&] ]] && break; token='#' ;;
            '>&'*|'<&'*|'&>'*|'>|'*) token=${text:0:2} ;;
            '&&'*|'||'*|';;'*|';&'*) token=${text:0:2}; ((++entry_ops)) ;;
            '|&'*) token='|&'; ((++entry_pipes)) ;;
            '|'*) token='|'; ((++entry_pipes)) ;;
            ';'*|'&'*) token=${text:0:1}; ((++entry_ops)) ;;
            *) if [[ $text =~ $plain ]]; then token=${BASH_REMATCH[0]}; else token=${text:0:1}; fi ;;
        esac
        prev=${token: -1} text=${text:${#token}}
    done
}

# One pass over distinct validated basenames, not history lines. Integer
# square roots soften heavy hitters; round cumulative shares to conserve 1000.
_wrapped_histogram() {
    local cmd i j hash byte n root next sum=0 cumulative=0 assigned=0
    local -a buckets=()
    ai_names=() ai_hits=() ai_total=0 tree_weights=()
    for ((i=0;i<16;i++)); do buckets[i]=0; done
    for cmd in "${order[@]}"; do
        n=${counts[$cmd]}
        hash=2166136261
        for ((i=0;i<${#cmd};i++)); do
            printf -v byte '%d' "'${cmd:i:1}"
            hash=$(( ((hash ^ byte) * 16777619) & 0xffffffff ))
        done
        j=$(( (hash ^ (hash >> 16)) & 15 ))
        root=$((n*10000)) next=$(((root+1)/2))
        while ((next<root)); do
            root=$next next=$(((root+n*10000/root)/2))
        done
        ((buckets[j]+=root, sum+=root))
        case $cmd in
            claude|codex|gemini|aider|opencode|copilot|cursor-agent|ollama|llm|goose|qwen|kiro-cli|amp|crush|droid|kimi|pi|dsh|sgpt|mods|gptme|openhands|plandex) ;;
            *) continue ;;
        esac
        ((ai_total+=n))
        for ((i=0;i<3;i++)); do
            ((n>${ai_hits[i]:-0})) || continue
            for ((j=2;j>i;j--)); do
                [[ ${ai_hits[j-1]+set} ]] || continue
                ai_hits[j]=${ai_hits[j-1]} ai_names[j]=${ai_names[j-1]}
            done
            ai_hits[i]=$n ai_names[i]=$cmd
            break
        done
    done
    for ((i=0;i<16;i++)); do
        cumulative=$((cumulative+buckets[i]))
        next=$((sum ? (1000*cumulative+sum/2)/sum : 0))
        tree_weights[i]=$((next-assigned)) assigned=$next
    done
}

# Scores compete against a small evidence floor. Earlier rules win ties;
# descriptions contain only fixed labels and aggregate, bounded numbers.
_wrapped_vote() {
    if (($1>winning)); then
        winning=$1 persona="The $2" persona_reason=${3:0:38} persona_detail=${4:0:38}
    fi
}

_wrapped_persona() {
    local winning=20 night=0 nav=0 filters=0 hosts=0 services=0 editors=0
    local packages=0 managers=0 checks=0 past=0 recalls=0 name n i
    persona='The Terminal Native' persona_reason="$total commands, $unique distinct" persona_detail="$switch_count command switches"
    if ((entry_total<3)); then
        persona_detail='Too few entries for a pattern'
        return 0
    fi
    for name in "${order[@]}"; do
        n=${counts[$name]}
        case $name in
            history|fc) ((recalls+=n)) ;;
            cd|ls|pwd|tree|z|zoxide|lsd|eza|pushd|popd|dirs) ((nav+=n)) ;;
            awk|sed|cut|sort|uniq|wc|tr|grep|rg|jq|xargs|tee|head|tail) ((filters+=n)) ;;
            ssh|scp|sftp|rsync|mosh) ((hosts+=n)) ;;
            docker|podman|kubectl|k3s|systemctl|journalctl|helm|ansible|ansible-playbook|virsh) ((services+=n)) ;;
            vi|vim|nvim|nano|emacs|helix|hx|tmux|screen|zellij) ((editors+=n)) ;;
            apt|apt-get|dnf|yum|pacman|yay|paru|zypper|apk|xbps-install|emerge|nix|nixos-rebuild)
                ((packages+=n, ++managers)) ;;
        esac
    done
    past=$((recalls+old_files+git_logs))
    checks=$((git_status+git_diff_calls+help_calls))
    for i in 23 0 1 2 3 4 5; do night=$((night+hours[i])); done

    # Blend rates with supporting behaviors; sparse timestamps never decide it.
    if ((past>=2)); then
        _wrapped_vote "$(((100*past+40*(history_search+old_files+git_logs))/total))" Archaeologist \
            "$recalls history calls, $git_logs Git digs" "$history_search history searches, $old_files by date"
    fi
    if ((repeats>=2)); then
        _wrapped_vote "$((125*repeats/(entry_total-1)+20*streak/total))" Optimist \
            "$repeats back-to-back repeats" "Longest command streak: $streak"
    fi
    if ((nav>=2)); then
        _wrapped_vote "$(((95*nav+40*(cd_ls+cd_up+pwd_calls))/total))" Cartographer \
            "$nav navigation commands" "$cd_ls cd-to-ls pairs, $cd_up steps up"
    fi
    if ((checks>=2)); then
        _wrapped_vote "$(((100*checks+30*(git_diff_calls+status_repeat))/total))" Perfectionist \
            "$git_status status checks, $git_diff_calls diffs" "$help_calls help calls, $status_repeat rechecks"
    fi
    if ((dated>=3 && dated*2>=total && night*2>=dated)); then
        _wrapped_vote "$((95*night/dated+15*dated/total))" 'Night Shift' \
            "$night of $dated timed calls at night" "23:00-05:59 local; peak $peak:00"
    fi
    if ((ai_total>=2 || agent_hits>=3)); then
        _wrapped_vote "$(((120+8*${#ai_names[@]})*ai_total/total+85*agent_hits/entry_total))" 'Vibe Coder' \
            "$ai_total AI CLI calls" "$agent_hits automation pattern matches"
    fi
    if ((pipeline_total>=2)); then
        _wrapped_vote "$((100*pipeline_total/entry_total+35*filters/total))" 'Orchestra Conductor' \
            "$pipeline_total entries with pipes" "$filters filter commands"
    fi
    if ((hosts+services>=2)); then
        _wrapped_vote "$(((100+25*(hosts>0 && services>0))*(hosts+services)/total+10*sudo_total/total))" Homelabber \
            "$hosts remote access commands" "$services service or container calls"
    fi
    if ((managers>=2 || (packages && fetch_calls) || fetch_calls>=3)); then
        _wrapped_vote "$(((90+25*(managers>=2)+20*(packages && fetch_calls))*(packages+fetch_calls)/total))" 'Distro Hopper' \
            "$packages package calls, $managers tools" "$fetch_calls system info calls"
    fi
    if ((editors>=2)); then
        _wrapped_vote "$((95*editors/total+15*switch_count/total))" 'Terminal Native' \
            "$editors editor or multiplexer calls" "$switch_count command switches"
    fi
    if ((unique>=5 && singles*2>=unique)); then
        _wrapped_vote "$((35*singles/unique+35*unique/total))" Collector \
            "$unique distinct commands" "$singles used just once"
    fi
    if ((brief*2>=entry_total && hits[0]*3>=total)); then
        _wrapped_vote "$((30*brief/entry_total+40*hits[0]/total))" Minimalist \
            "$brief entries of 12 bytes or less" "Top command: $((100*hits[0]/total))% of calls"
    fi
}

# Only validated basenames and aggregate statistics leave the function.
analyze() {
    local LC_ALL=C line stamp='' date hour day pair run=0 cmd i j best=0
    local -A counts=() active=() pairs=()
    local -a order=() pair_order=() day_order=()
    local marker='^#([0-9]{1,12})$' executable
    local git_action='^[[:space:]]+(status|commit|push|diff)($|[[:space:];|&<>])'
    local up_one='^[[:space:]]+\.\.[[:space:]]*$'
    # Accept a literal or a single quoted value, but never expand shell syntax.
    local assignment="^[a-zA-Z_][a-zA-Z0-9_]*=('[^']*'|\"[^\"\\\`$]*\"|[a-zA-Z0-9_./:+,@%=-]*)[[:space:]]+"
    local command='^([a-zA-Z0-9_./+@-]+)($|[[:space:];|&<>])'

    # Only a leading downloader, simple words and one direct pipe. Quoted
    # arguments are opaque; reject escapes, substitutions and compound syntax.
    local word="('[^']*'|\"[^\"\\\`$]*\"|[a-zA-Z0-9_./:+,@%=?~-]+)"
    local download="^([[:blank:]]+$word)+[[:blank:]]*\|[[:blank:]]*"
    download+='(sudo[[:blank:]]+)?(/usr/bin/|/bin/)?(bash|sh)'
    download+="([[:blank:]]+-s([[:blank:]]+$word)*)?([[:blank:]]+#.*)?[[:blank:]]*$"

    # Require operands, not option flags, in these two simple pipelines.
    local operand="('[^-'][^']*'|\"[^\"\\\`$-][^\"\\\`$]*\"|[a-zA-Z0-9_./:+,@%=?~][a-zA-Z0-9_./:+,@%=?~-]*)"
    local cat_pipe="^[[:blank:]]+$operand[[:blank:]]*\|[[:blank:]]*grep[[:blank:]]+$operand[[:blank:]]*$"
    local count_pipe="^[[:blank:]]+$operand[[:blank:]]+$operand[[:blank:]]*\|[[:blank:]]*wc[[:blank:]]+-l[[:blank:]]*$"
    local help_flag="^[[:blank:]]+--help([[:blank:]]+$word)*[[:blank:]]*$"
    local history_pipe="^[[:blank:]]*\|[[:blank:]]*(grep|rg)([[:blank:]]+$word)+[[:blank:]]*$"
    local directory="^[[:blank:]]+$word[[:blank:]]*$" dest
    local hidden='^[[:blank:]]+-(a|la|al)[[:blank:]]*$'
    local previous='' original='' prior='' kind='' args stage pipeline request
    local -a stages=()

    # A small fixed vocabulary keeps typo checks independent of history size.
    # Recognized commands are never typo sources. For two-letter targets,
    # only consider reversed letters, not arbitrary one-letter changes.
    local last_exe='' bare='' name
    local -A targets=() known=() corrections=()
    local -a correction_order=()
    for name in git sudo python python3 pip pip3 docker podman kubectl systemctl \
        npm npx pnpm yarn node cargo rustc make cmake gcc java javac gofmt \
        curl wget ssh scp rsync grep find sort head tail cat echo printf touch \
        mkdir chmod chown tar unzip bash source apt pacman dnf brew install \
        vim nvim nano code tmux clear pwd history exit fastfetch neofetch; do
        targets[$name]=1 known[$name]=1
    done
    for name in ls cd cp mv rm ps du df dd ln tr wc id ip sh su vi go rg ag \
        env sed awk cut man top less more test date time kill sshd zsh fish \
        zip gzip g++ cc gdb tig get set bat tac tee diff fmt file which who \
        yarnpkg python2 ruby perl php dot dotnet gradle mvn vimdiff chgrp; do
        known[$name]=1
    done

    fast_shooter=0 script_retry=0 pwd_calls=0 clear_calls=0 boomerang=0 vim_escape=0 status_repeat=0
    friday_push=0 sudo_retry=0 python_swap=0 fetch_calls=0 cat_grep=0 grep_count=0 ls_hidden=0
    typo_target='' typo_target_hits=0 python_swaps=0 pip_swaps=0
    fastfetch_calls=0 neofetch_calls=0 microfetch_calls=0
    shell_pipes=0
    cd_ls=0 help_calls=0 history_search=0 git_diff_calls=0
    entry_total=0 total=0 unique=0 singles=0 streak=0 streak_cmd='' dated=0 peak='' days=0
    pair_first='' pair_second='' pair_hits=0 switch_count=0 book_first='' book_last=''
    busiest_date='' busiest_count=0 weekend=0
    git_total=0 git_status=0 git_commit=0 git_push=0 sudo_total=0 cd_total=0 cd_up=0
    hours=() top=() hits=()
    for ((i=0; i<24; i++)); do hours[i]=0; done
    for ((i=0; i<5; i++)); do top[i]=''; hits[i]=0; done
    [[ -z ${year:-} || $year =~ ^[0-9]{4}$ ]] || return 2

    # Look ahead for closed heredocs. Don't swallow the rest of a truncated
    # history or count pasted program lines as shell commands.
    local -a input=()
    local pos end stop delimiter part body_lines body_bytes program_lines
    local entry_bytes entry_lines extra_bytes entry_pipes entry_ops
    local previous_lines=0 previous_end=0 repeats=0 brief=0 git_logs=0 old_files=0
    monster_bytes=0 monster_pipes=0 monster_ops=0 monster_lines=0 pipeline_total=0
    local opener="(^|[^<])<<-?[[:blank:]]*['\"]?([a-zA-Z_][a-zA-Z0-9_]*)['\"]?[[:blank:]]*$"
    local code='(^|[^[:alnum:]_])(import|from|def|print|open|assert|read_text|write_text|console|require|const|function|echo|printf|grep|sed|awk|export|set|if|for|while)([^[:alnum:]_]|$)'
    local interpreter='(^|[[:blank:]/])(python[23]?|node|ruby|perl|bash|sh|zsh)([[:blank:]]|$)'
    local runner='^(docker|podman|kubectl|ssh|sudo|env|bash|sh|zsh)$'
    local inline='(bash|sh|zsh|python[23]?|node|perl|ruby)[[:blank:]]+-[a-z]*[ce]([[:blank:]]|$)'
    local blob='[[:alnum:]+/]{160,}' decode='[|][[:blank:]]*base64[[:blank:]]+(-d|--decode)([[:blank:]|]|$)'
    local ops family count
    local -A candidates=()
    agent_scripts=0 agent_encoded=0 agent_chains=0 agent_hits=0 agent_share='0%' agent_label=''
    local raw_record='' previous_record=''
    if [[ ${1-} == atuin ]]; then mapfile -d '' -t input; else mapfile -t input; fi
    for ((pos=0;pos<${#input[@]};pos++)); do
        line=${input[pos]%$'\r'}
        if [[ -n ${1-} ]]; then
            # Imported formats have explicit record boundaries. Never interpret a command
            # beginning with #digits as the next record's timestamp.
            stamp=${line%%$'\t'*}
            [[ $stamp =~ ^[0-9]{1,12}$ ]] || stamp=''
            line=${line#*$'\t'}
        elif [[ $line =~ $marker ]]; then
            stamp=${BASH_REMATCH[1]}
            continue
        fi
        # A marker applies only to the immediately following physical line.
        date=''
        if [[ -n $stamp ]]; then
            printf -v date '%(%Y-%m-%d %u %H)T' "$((10#$stamp))" || date=''
            stamp=''
        fi
        entry_bytes=${#line} entry_lines=1 extra_bytes=0
        line=${line#"${line%%[![:space:]]*}"}
        [[ -n $line && $line != '#'* ]] || continue
        body_lines=0 body_bytes=0 program_lines=0
        if [[ ${1-} == atuin ]]; then
            raw_record=$line
            if [[ $line == *$'\n'* ]]; then
                line=${line%%$'\n'*}
                while IFS= read -r part; do
                    ((++entry_lines))
                    body_bytes=$((body_bytes+${#part}+1))
                    [[ $part =~ $code ]] && ((++program_lines))
                done <<< "${raw_record#*$'\n'}"
                body_lines=$((entry_lines-1))
            fi
        elif [[ -z ${1-} && $line == *'<<'* && $line =~ $opener ]]; then
            delimiter=${BASH_REMATCH[2]}
            stop=$((pos+513))
            ((stop < ${#input[@]})) || stop=${#input[@]}
            for ((end=pos+1;end<stop;end++)); do
                part=${input[end]%$'\r'}
                extra_bytes=$((extra_bytes+1+${#part}))
                part=${part#"${part%%[!$'\t']*}"}
                if [[ $part == "$delimiter" || $part == "$delimiter'" || $part == "$delimiter\"" ]]; then
                    body_lines=$((end-pos-1))
                    entry_lines=$((end-pos+1)) entry_bytes=$((entry_bytes+extra_bytes))
                    pos=$end
                    break
                fi
                [[ $part =~ $marker ]] && break
                body_bytes=$((body_bytes+${#part}+1))
                [[ $part =~ $code ]] && ((++program_lines))
            done
        fi
        [[ -z ${year:-} || ${date%%-*} == "$year" ]] || continue
        # Encoded fragments can occur outside a complete heredoc in saved history.
        if ((${#line} >= 120)) && [[ $line =~ ^[[:alnum:]+/]{120,}={0,2}$ ]]; then continue; fi
        # Only the preceding entry is needed for literal retry comparisons.
        previous=$original prior=$kind last_exe=$bare original='' kind='' bare=''
        line=${line%"${line##*[![:space:]]}"}
        case $line in
            :q|:q!|:wq|:wq!) ((++vim_escape)); continue ;;
        esac
        original=$line
        _wrapped_command || continue
        ((++entry_total))
        if [[ ${1-} == atuin ]]; then
            [[ $raw_record == "$previous_record" ]] && ((++repeats))
            previous_record=$raw_record
        elif [[ $original == "$previous" ]] && ((entry_lines==previous_lines)); then
            for ((i=1;i<entry_lines;i++)); do
                [[ ${input[pos-i+1]} == "${input[previous_end-i+1]}" ]] || break
            done
            if ((i==entry_lines)); then ((++repeats)); fi
        fi
        previous_lines=$entry_lines previous_end=$pos
        if ((entry_bytes<=12)); then ((++brief)); fi

        # Only count repeated combinations of independent signals. No line
        # qualifies just for being long, using a container, or calling a CLI.
        family=''
        if ((body_lines>=4 && body_bytes+${#line}>=200 && program_lines>=2)) && [[ $line =~ $interpreter ]]; then
            if [[ $cmd =~ $runner ]]; then family=script
            elif ((body_bytes>=400 && program_lines>=3)); then family=script
            fi
        elif ((${#line}>=180)) && [[ $cmd == printf || $cmd == echo ]] &&
             [[ $line =~ $decode && $line =~ $blob && $line == *'|'*'|'* ]]; then
            family=encoded
        elif ((${#line}>=350)) && [[ $line =~ $code ]]; then
            ops=${line//&&/;}; ops=${ops//\|\|/;}; ops=${ops//[^;|]/}
            if ((${#ops}>=4)) && [[ $line =~ $inline ]]; then
                family=chain
            elif ((${#line}>=600 && ${#ops}>=6)) &&
                 [[ $line =~ (head|tail|sed|grep|awk)[[:blank:]] && $line =~ (printf|echo)[[:blank:]] ]]; then
                family=chain
            fi
        fi
        if [[ -n $family ]]; then
            # Only use validated basenames and fixed labels as keys.
            name=$family:$cmd
            candidates[$name]=$(( ${candidates[$name]:-0} + 1 ))
        fi

        # These patterns deliberately match the entire original invocation,
        # not a prefix cut off at a pipe (or at the four-stage limit).
        args=${line#"$executable"}
        case $cmd in
            history) [[ $args =~ $history_pipe ]] && ((++history_search)) ;;
            curl|wget) [[ $args =~ $download ]] && ((++shell_pipes)) ;;
            cat) [[ $args =~ $cat_pipe ]] && ((++cat_grep)) ;;
            grep) [[ $args =~ $count_pipe ]] && ((++grep_count)) ;;
        esac

        pipeline=$line
        if [[ $line == *'|'* ]]; then _wrapped_pipeline "$line"; else stages=("$line"); fi
        entry_pipes=0 entry_ops=0
        if ((entry_bytes>monster_bytes)) || [[ $line == *'|'* && ${#stages[@]} == 1 ]]; then
            [[ $original != *['|;&']* ]] || _wrapped_separators "$original"
        else
            entry_pipes=$((${#stages[@]}-1))
        fi
        if ((entry_pipes)); then ((++pipeline_total)); fi
        if ((entry_bytes>monster_bytes)); then
            monster_bytes=$entry_bytes monster_lines=$entry_lines
            monster_pipes=$entry_pipes monster_ops=$entry_ops
        fi
        for stage in "${!stages[@]}"; do
            line=${stages[stage]}
            if ((stage)); then
                line=${line#"${line%%[![:space:]]*}"}
                _wrapped_command || break
                prior=$kind last_exe=$bare bare=''
            fi
            if [[ $cmd == sudo ]]; then
                ((++sudo_total))
                if _wrapped_sudo; then
                    # Compare the entire request, including assignments and
                    # the original pipeline suffix, only across input lines.
                    if ((!stage)) && [[ -n $prior && $previous == "$request${pipeline:${#stages[0]}}" ]]; then
                        ((++sudo_retry))
                    fi
                else
                    cmd=sudo executable=sudo line=sudo
                fi
            fi
            line=${line%"${line##*[![:space:]]}"}
            [[ $executable == "$cmd" ]] && bare=$cmd
            if [[ -n $last_exe ]]; then
                if [[ $executable == "./$last_exe" || $executable == "$last_exe.sh" ||
                      $executable == "./$last_exe.sh" ]]; then
                    ((++script_retry))
                elif [[ -n $bare && $bare != "$last_exe" && ! ${known[$last_exe]+yes} ]]; then
                    if [[ $last_exe:$bare == sl:ls || $last_exe:$bare == dc:cd ]] ||
                        { [[ ${targets[$bare]+yes} ]] && _wrapped_one_edit "$last_exe" "$bare"; }; then
                        ((++fast_shooter))
                        if [[ ! ${corrections[$bare]+seen} ]]; then
                            correction_order+=("$bare")
                            corrections[$bare]=0
                        fi
                        ((++corrections[$bare]))
                    fi
                fi
            fi

            # Keep action tags distinct from real executable names.
            kind=$cmd args=${line#"$executable"}
            if [[ $cmd == man || $cmd == help ||
                  ( ${#stages[@]} == 1 && $args == *--help* && $args =~ $help_flag ) ]]; then
                ((++help_calls))
            fi
            case $cmd in
                git)
                    ((++git_total))
                    if [[ $args =~ ^[[:blank:]]+(log|reflog|blame|show|bisect)($|[[:blank:]]) ]]; then ((++git_logs)); fi
                    if [[ $args =~ $git_action ]]; then
                        case ${BASH_REMATCH[1]} in
                            status)
                                ((++git_status))
                                kind=git:status
                                [[ $prior == git:status ]] && ((++status_repeat)) ;;
                            commit) ((++git_commit)) ;;
                            diff) ((++git_diff_calls)) ;;
                            push)
                                ((++git_push))
                                [[ $date == *' 5 '* && ${date##* } > 16 ]] && ((++friday_push)) ;;
                        esac
                    fi ;;
                cd)
                    ((++cd_total))
                    if [[ $args =~ $up_one ]]; then
                        ((++cd_up))
                        kind=cd:operand
                        [[ $prior == cd:into ]] && ((++boomerang))
                    elif [[ $args =~ $directory ]]; then
                        dest=${BASH_REMATCH[1]}
                        case $dest in \'*|\"*) dest=${dest:1:-1} ;; esac
                        [[ -n $dest && $dest != -?* ]] && kind=cd:operand
                        # A single parent step only retraces a one-level descent.
                        dest=${dest#./}
                        dest=${dest%/}
                        case $dest in
                            ''|.|..|-*|*/*|'~'*|*'?'*|*'*'*|*'['*|*'$'*|*'\'*) ;;
                            *) kind=cd:into ;;
                        esac
                    fi ;;
                find) [[ $args =~ [[:blank:]]-([amc]time|[amc]min|newer)[[:blank:]] ]] && ((++old_files)) ;;
                pwd) ((++pwd_calls)) ;;
                clear) ((++clear_calls)) ;;
                python3) [[ $prior == python ]] && ((++python_swaps)) ;;
                pip3) [[ $prior == pip ]] && ((++pip_swaps)) ;;
                ls)
                    [[ $prior == cd:operand || $prior == cd:into ]] && ((++cd_ls))
                    if [[ -z $args ]]; then
                        kind=ls:bare
                    elif [[ $prior == ls:bare && $args =~ $hidden ]]; then
                        ((++ls_hidden))
                    fi ;;
            esac
            ((++total))
            if [[ ! ${counts[$cmd]+seen} ]]; then
                order[unique]=$cmd
                ((++unique))
                counts[$cmd]=0
            fi
            counts[$cmd]=$((counts[$cmd] + 1))
            if [[ $cmd == "$book_last" ]]; then
                ((++run))
            else
                if [[ -z $book_last ]]; then
                    book_first=$cmd
                else
                    ((++switch_count))
                    # A colon cannot occur in either validated basename.
                    pair=$book_last:$cmd
                    if [[ ! ${pairs[$pair]+seen} ]]; then
                        pair_order+=("$pair")
                        pairs[$pair]=0
                    fi
                    ((++pairs[$pair]))
                fi
                book_last=$cmd run=1
            fi
            if ((run > streak)); then streak=$run streak_cmd=$cmd; fi

            if [[ -n $date ]]; then
                ((++dated))
                hour=${date##* }
                ((++hours[10#$hour]))
                [[ $date == *' '[67]' '* ]] && ((++weekend))
                day=${date%% *}
                if [[ ! ${active[$day]+seen} ]]; then
                    day_order+=("$day")
                    active[$day]=0
                fi
                ((++active[$day]))
            fi
            # Don't treat compound command bodies as a simple pipeline.
            case $cmd in
                if|then|elif|else|while|until|for|select|case|do|function|coproc) break ;;
            esac
        done
    done
    for name in "${!candidates[@]}"; do
        count=${candidates[$name]}
        ((count>=3)) || continue
        case $name in
            script:*) agent_scripts=$((agent_scripts+count)) ;;
            encoded:*) agent_encoded=$((agent_encoded+count)) ;;
            chain:*) agent_chains=$((agent_chains+count)) ;;
        esac
    done
    agent_hits=$((agent_scripts+agent_encoded+agent_chains))
    if ((agent_hits)); then
        # Round down the share of *matches*, not a probability of authorship.
        agent_share="$((100*agent_hits/entry_total))%"
        if [[ $agent_share == '0%' ]]; then
            agent_share='<1%'
            agent_label='Less than 1% matched'
        elif ((100*agent_hits%entry_total)); then
            agent_label="At least $agent_share matched"
        else
            agent_label="$agent_share matched"
        fi
    fi
    # Clear captures without assigning BASH_REMATCH (readonly in older Bash).
    [[ '' =~ x ]] || :
    python_swap=$((python_swaps + pip_swaps))
    fastfetch_calls=${counts[fastfetch]:-0}
    neofetch_calls=${counts[neofetch]:-0}
    microfetch_calls=${counts[microfetch]:-0}
    fetch_calls=$((fastfetch_calls + neofetch_calls + microfetch_calls))
    # Compare final counts in input order so the first seen wins ties.
    for name in "${correction_order[@]}"; do
        if ((corrections[$name] > typo_target_hits)); then
            typo_target=$name typo_target_hits=${corrections[$name]}
        fi
    done
    for pair in "${pair_order[@]}"; do
        if ((pairs[$pair] > pair_hits)); then
            pair_hits=${pairs[$pair]} pair_first=${pair%:*} pair_second=${pair#*:}
        fi
    done
    days=${#active[@]}
    for day in "${day_order[@]}"; do
        if ((active[$day] > busiest_count)); then
            busiest_count=${active[$day]} busiest_date=$day
        fi
    done
    for ((i=0; i<24; i++)); do
        if ((hours[i] > best)); then
            best=${hours[i]}
            printf -v peak '%02d' "$i"
        fi
    done
    # Stable insertion into five slots, not a sort of the entire command set.
    for cmd in "${order[@]}"; do
        if ((counts[$cmd] == 1)); then ((++singles)); fi
        for ((i=0; i<5; i++)); do
            if ((counts[$cmd] > hits[i])); then
                for ((j=4; j>i; j--)); do
                    hits[j]=${hits[j-1]} top[j]=${top[j-1]}
                done
                hits[i]=${counts[$cmd]} top[i]=$cmd
                break
            fi
        done
    done
    _wrapped_histogram
    _wrapped_persona
    return 0
}

# Convert fish's saved entries to the analyzer's timestamp/command stream.
# Only top-level cmd/when fields are used; paths and other metadata are ignored.
fish_history() {
    local line cmd='' stamp='' have=0
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        if [[ $line == '- cmd: '* ]]; then
            if ((have)); then
                printf '%s\t' "$stamp"
                fish_command "$cmd"
            fi
            cmd=${line#- cmd: } stamp='' have=1
        elif ((have)) && [[ $line =~ ^'  when: '([0-9]{1,12})$ ]]; then
            stamp=${BASH_REMATCH[1]}
        fi
    done
    if ((have)); then
        printf '%s\t' "$stamp"
        fish_command "$cmd"
    fi
}

# A fish entry can contain escaped newlines. Count only its first command line,
# while distinguishing a literal backslash (\\) from a newline escape (\n).
fish_command() {
    local rest=$1 out='' head
    while [[ $rest == *\\* ]]; do
        head=${rest%%\\*}; rest=${rest#*\\}
        out+=$head
        case $rest in
            n*) rest=''; break ;;
            \\*) out+='\'; rest=${rest:1} ;;
            *) out+='\'${rest:0:1}; rest=${rest:1} ;;
        esac
    done
    printf '%s\n' "$out$rest"
}

# Fish history starts with a top-level command field; Bash history does not.
history_format() {
    local line
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*$ ]] && continue
        [[ $line == '- cmd: '* ]] && { printf 'fish\n'; return; }
        _wrapped_zsh_header "$line" && { printf 'zsh\n'; return; }
        break
    done
    printf 'bash\n'
}

# Five scanlines per glyph. Half blocks bevel the corners and narrow stems.
_wrapped_type() {
    local text=${1^^} ink=$2 ch gap='' i r
    local -a glyph scanlines=('' '' '' '' '')

    for ((i=0; i<${#text}; i++)); do
        ch=${text:i:1}
        case $ch in
            '{') glyph=('  ▄███' '  ██  ' '███   ' '  ██  ' '  ▀███') ;;
            '}') glyph=('███▄  ' '  ██  ' '   ███' '  ██  ' '███▀  ') ;;
            A) glyph=('▄███▄' '██ ██' '█████' '██ ██' '██ ██') ;;
            B) glyph=('████▄' '██ ▐█' '████▄' '██ ▐█' '████▀') ;;
            C) glyph=('▄████' '██   ' '██   ' '██   ' '▀████') ;;
            D) glyph=('████▄' '██ ██' '██ ██' '██ ██' '████▀') ;;
            E) glyph=('████' '██  ' '███▀' '██  ' '████') ;;
            F) glyph=('████' '██  ' '███▀' '██  ' '██  ') ;;
            G) glyph=('▄████' '██   ' '██ ██' '██ ▐█' '▀███▀') ;;
            H) glyph=('██ ██' '██ ██' '█████' '██ ██' '██ ██') ;;
            I) glyph=('██' '██' '██' '██' '██') ;;
            J) glyph=('  ▐█' '  ▐█' '  ▐█' '█▄▐█' '▀██▀') ;;
            K) glyph=('██ ██' '██▄█▀' '███▀ ' '██▀█▄' '██ ██') ;;
            L) glyph=('██  ' '██  ' '██  ' '██  ' '████') ;;
            M) glyph=('█▄  ▄█' '██▄▄██' '██████' '█▌▀▀▐█' '█▌  ▐█') ;;
            N) glyph=('██  █' '██▄ █' '█▀█▄█' '█ ▀██' '█  ██') ;;
            O) glyph=('▄███▄' '██ ██' '██ ██' '██ ██' '▀███▀') ;;
            P) glyph=('███▄' '█▌▐█' '███▀' '█▌  ' '█▌  ') ;;
            Q) glyph=('▄███▄' '██ ██' '██ ██' '██▄██' '▀██▀█') ;;
            R) glyph=('████▄' '██ ██' '████▀' '██▀█▄' '██ ██') ;;
            S) glyph=('▄████' '██▄  ' '▀███▄' '  ▀██' '████▀') ;;
            T) glyph=('██████' '  ██  ' '  ██  ' '  ██  ' '  ██  ') ;;
            U) glyph=('██ ██' '██ ██' '██ ██' '██ ██' '▀███▀') ;;
            V) glyph=('██ ██' '██ ██' '██ ██' '▀█▄█▀' ' ▀█▀ ') ;;
            W) glyph=('█▌ ▐█' '█▌ ▐█' '█▌█▐█' '█████' '▀█▀█▀') ;;
            X) glyph=('██ ██' '▀█▄█▀' ' ▐█▌ ' '▄█▀█▄' '██ ██') ;;
            Y) glyph=('██ ██' '▀█▄█▀' ' ▀█▀ ' ' ▐█▌ ' ' ▐█▌ ') ;;
            Z) glyph=('█████' '  ▄█▀' ' ▄█▀ ' '▄█▀  ' '█████') ;;
            0) glyph=('▄███▄' '█▌▄██' '█▌█▐█' '██▀▐█' '▀███▀') ;;
            1) glyph=('▄██ ' '▀██ ' ' ██ ' ' ██ ' '████') ;;
            2) glyph=('████▄' '   ██' '▄███▀' '██   ' '█████') ;;
            3) glyph=('████▄' '   ██' ' ▀██▄' '   ██' '████▀') ;;
            4) glyph=('██ ██' '██ ██' '█████' '   ██' '   ██') ;;
            5) glyph=('█████' '██   ' '████▄' '   ██' '████▀') ;;
            6) glyph=('▄████' '██   ' '████▄' '██ ██' '▀███▀') ;;
            7) glyph=('█████' '  ▄██' ' ▄██▀' ' ██▀ ' ' ██  ') ;;
            8) glyph=('▄███▄' '██ ██' '▄███▄' '██ ██' '▀███▀') ;;
            9) glyph=('▄███▄' '██ ██' '▀████' '   ██' '████▀') ;;
            %) glyph=('██   █' '██  █ ' '  ██  ' ' █  ██' '█   ██') ;;
            .) glyph=('  ' '  ' '  ' '  ' '██') ;;
            :) glyph=('  ' '██' '  ' '██' '  ') ;;
            -) glyph=('    ' '    ' '████' '    ' '    ') ;;
            *) center "$ink" "$text"; return ;;
        esac
        for ((r=0; r<5; r++)); do
            scanlines[r]+=$gap${glyph[r]}
        done
        if (( ${#scanlines[0]} > width )); then
            center "$ink" "$text"
            return
        fi
        gap=' '
    done
    for ((r=0; r<5; r++)); do
        center "$ink" "${scanlines[r]}"
    done
}

banner() {
    local value=$1
    if [[ $value =~ ^([0-9]+)(%?)$ && $roll -lt 8 ]]; then
        value=$((10#${BASH_REMATCH[1]}*(64-(8-roll)*(8-roll))/64))${BASH_REMATCH[2]}
    fi
    _wrapped_type "$value" "$accent"
}

cover() {
    if [[ $brand == ATUIN && $width -lt 41 ]]; then
        _wrapped_type ATUIN "$accent"
    else
        _wrapped_type "{$brand}" "$accent"
    fi
    center "$accent" "$waveform"
    _wrapped_type WRAPPED "$pop"
}

# Zsh EXTENDED_HISTORY: start time in seconds, elapsed seconds, then command.
_wrapped_zsh_header() {
    [[ $1 =~ ^:[[:blank:]]+([0-9]{1,12}):[0-9]+\; ]]
}

# Use the same timestamp<TAB>command records as fish. A backslash before
# a physical newline in a saved Zsh entry introduces a continuation line.
zsh_history() {
    local LC_ALL=C line stamp continued=0
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        if ((!continued)); then
            stamp=''
            if _wrapped_zsh_header "$line"; then
                stamp=${BASH_REMATCH[1]} line=${line#"${BASH_REMATCH[0]}"}
            elif [[ $line == '\:'* ]]; then
                line=${line:1}
            fi
            printf '%s\t%s\n' "$stamp" "$line"
        fi
        if [[ $line == *'\' ]]; then continued=1; else continued=0; fi
    done
}

# Atuin's {time} is a calendar string, not an epoch. Request UTC and count
# Gregorian days since 1970; analyze then applies the local zone (including DST).
_wrapped_atuin_records() {
    local LC_ALL=C row='' y m d h min s prev days stamp seen=0
    local pattern='^([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})'$'\t'
    local -a start=(0 0 31 59 90 120 151 181 212 243 273 304 334 365)
    while IFS= read -r -d '' row; do
        [[ $row =~ $pattern ]] || return 1
        y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
        h=$((10#${BASH_REMATCH[4]})) min=$((10#${BASH_REMATCH[5]})) s=$((10#${BASH_REMATCH[6]}))
        local leap=$((y%4==0 && (y%100!=0 || y%400==0)))
        ((y>=1970 && m>=1 && m<=12 && d>=1 && d<=start[m+1]-start[m]+(m==2 && leap) &&
          h<24 && min<60 && s<60)) || return 1
        row=${row:20}
        [[ -n $row ]] || continue
        seen=1
        # Exclude distant years before buffering, but keep both sides of New Year.
        if [[ -n ${year:-} ]] && ((y!=10#$year && !(m==12 && d==31 && y+1==10#$year) &&
                                  !(m==1 && d==1 && y-1==10#$year))); then continue; fi
        prev=$((y-1))
        days=$((365*(y-1970) + prev/4 - prev/100 + prev/400 - 477 + start[m] + (m>2 && leap) + d-1))
        stamp=$(((days*24+h)*3600 + min*60 + s))
        printf '%s\t%s\0' "$stamp" "$row"
    done
    # Reject truncated exports as well as an empty database. A valid export
    # with zero matches for --year is not an excuse to switch sources.
    ((seen)) && [[ -z $row ]]
}

_wrapped_load_atuin() {
    command -v atuin >/dev/null || return 1
    # Run analyze in this shell and check *all* pipeline stages, even if the
    # CLI fails after writing some data. Do not copy raw history into a string.
    local -
    local restore=0 status=0
    set +m
    set -o pipefail
    shopt -q lastpipe || restore=1
    shopt -s lastpipe
    ATUIN_FILTER_MODE=global atuin history list --reverse true --timezone utc --print0 \
        --format $'{time}\t{command}' </dev/null 2>/dev/null |
        _wrapped_atuin_records | analyze atuin || status=$?
    if ((restore)); then shopt -u lastpipe; fi
    return "$status"
}

_wrapped_load_shell() {
    local shell=${SHELL:-bash} format
    shell=${shell##*/}
    if [[ $mode != file ]]; then
        file=${HISTFILE:-}
        if [[ -z $file ]]; then
            case $shell in
                fish) file=${XDG_DATA_HOME:-$HOME/.local/share}/fish/fish_history ;;
                zsh) file=${ZDOTDIR:-$HOME}/.zsh_history ;;
                *) file=$HOME/.bash_history ;;
            esac
        fi
    fi
    [[ -f $file && -r $file ]] || fail 'Cannot read history. Try --file PATH or --demo.'
    format=$(history_format < "$file")
    if [[ $format == fish ]]; then
        source_name=fish brand=FISH
        analyze fish < <(fish_history < "$file")
    elif [[ $format == zsh || ${file##*/} == *zsh* || ${file##*/} == .zhistory ||
            ( $mode != file && $shell == zsh ) ]]; then
        source_name=Zsh brand=ZSH
        analyze fish < <(zsh_history < "$file")
    else
        source_name=Bash brand=BASH
        analyze < "$file"
    fi
}

load_history() {
    label=${year:-SAVED HISTORY}
    case $mode in
        demo)
            label="DEMO  /  ${year:-2026}" source_name=Demo brand=BASH
            analyze < <(demo_history) ;;
        file|shell) _wrapped_load_shell ;;
        ''|auto|atuin)
            if _wrapped_load_atuin; then
                source_name=Atuin brand=ATUIN
            elif [[ $mode == atuin ]]; then
                fail 'Cannot load Atuin history. Check the CLI version and saved entries, or try --shell.'
            else
                _wrapped_load_shell
            fi ;;
    esac
}

# Draw a 35 x 9 tree. Each hex digit is a bud fed by one histogram
# bucket. Use an ASCII stencil so padding works even in the C locale.
grow_tree() {
    local -a feed stencil leaves=(' ' '·' '◦' '•' '●')
    local i x y bud n level row code left right
    local -a pad=('  ' ' ' '') limb=('-' '--' '---')
    for ((i=0; i<16; i++)); do
        # A little spill into adjacent clusters softens sharp peaks.
        feed[i]=$(( (4*tree_weights[i] + tree_weights[(i+15)%16] + tree_weights[(i+1)%16])/6 ))
    done
    left=$(( (feed[15]+feed[0]+feed[1]+35)/145 ))
    right=$(( (feed[12]+feed[13]+feed[14]+35)/145 ))
    (( left <= 2 )) || left=2
    (( right <= 2 )) || right=2
    stencil=(
        '         33445566778899'
        '    12233344555\|/788899aaaab'
        '  01122\|/334|6 LR 889a\|/bbcdd'
        "${pad[left]}011\\|/${pad[2-left]}L--R5L---T 9Q---J${pad[2-right]}c\\|/dde"
        "${pad[left]}ff1 L-${limb[left]}R L---R |Q-JbcQ--${limb[right]}J ee"
        '  0fff21 L----RLRUJQ---J ddddee'
        '     f    3   L-T|QJ  c    e'
        '       0       QJUJ      d'
        '    ,.   --/---J L--\---  .,'
    )
    tree_rows=()
    for ((y=0; y<9; y++)); do
        printf -v code '%-35s' "${stencil[y]}"
        row=
        for ((x=0; x<35; x++)); do
            bud=${code:x:1}
            case $bud in
                [0-9a-f])
                    n=$((16#$bud))
                    # Fixed staggered thresholds: no global seed or redraw
                    # cascade when a single command enters the histogram.
                    level=$(( (feed[n] + (x*89 + y*47 + x*y*17 + x*x*13)%143 + 23)/48 ))
                    if (( y>5 || x<3 || x>30 || (y==0 && (x<12 || x>20)) )); then
                        level=$((level>2 ? 1+(level>3) : 0))
                    elif (( y==5 || (y==1 && (x<6 || x>25)) )); then
                        level=$((level>0 ? level-1 : 0))
                    fi
                    (( level <= 4 )) || level=4
                    row+=${leaves[level]} ;;
                Q) row+=╭ ;; R) row+=╮ ;; L) row+=╰ ;; J) row+=╯ ;;
                T) row+=┤ ;; U) row+=├ ;; '|') row+=│ ;; -) row+=─ ;;
                /) row+=╱ ;; \\) row+=╲ ;; ,) row+=ˎ ;; .) row+=ˏ ;;
                *) row+=' ' ;;
            esac
        done
        tree_rows[y]=$row
    done
}

# Draw the same cells as vector shapes, independent of the viewer's Unicode font.
svg_tree() {
    local x y glyph path color r line
    for y in "${!tree_rows[@]}"; do
        line=${tree_rows[y]}
        for ((x=0;x<35;x++)); do
            glyph=${line:x:1} path='' r=0
            case $glyph in
                ' ') continue ;;
                ·) r=3 color='#329b75' ;; ◦) r=5 color='#6ad6a3' ;;
                •) r=7 color='#46f99c' ;; ●) r=10 color='#d7ff70' ;;
                ˎ|ˏ) r=3 color='#ff88d7' ;;
                ─) path='M-11 0H11' ;; │) path='M0 -16V16' ;;
                ╲) path='M-11 -16L11 16' ;; ╱) path='M-11 16L11 -16' ;;
                ╭) path='M0 16Q0 0 11 0' ;; ╮) path='M0 16Q0 0 -11 0' ;;
                ╰) path='M0 -16Q0 0 11 0' ;; ╯) path='M0 -16Q0 0 -11 0' ;;
                ┤) path='M0 -16V16M0 0H-11' ;; ├) path='M0 -16V16M0 0H11' ;;
            esac
            if ((r)); then
                printf '<circle cx="%d" cy="%d" r="%d" fill="%s"/>\n' "$((76+x*22))" "$((154+y*32))" "$r" "$color"
            elif [[ $path ]]; then
                printf '<path transform="translate(%d %d)" d="%s" stroke="#ffb5d9" stroke-width="5" stroke-linecap="round" fill="none"/>\n' "$((76+x*22))" "$((154+y*32))" "$path"
            fi
        done
    done
}

# Only fixed labels, numeric metrics and a small public vocabulary leave the TUI.
share_svg() {
    local i name y n
    printf '%s\n' '<svg xmlns="http://www.w3.org/2000/svg" width="900" height="1000" viewBox="0 0 900 1000">' \
        '<title>Bash Wrapped — terminal tree</title>' '<rect width="900" height="1000" fill="#0c1618"/>' \
        '<g font-family="DejaVu Sans Mono,monospace" fill="#f2fff9" text-anchor="middle">'
    printf '<text x="450" y="78" font-weight="bold" font-size="37" fill="#46f99c">{%s} <tspan fill="#ff88d7">WRAPPED</tspan></text>\n' "$brand"
    svg_tree
    printf '<text x="450" y="505" font-size="46" font-weight="bold">%s</text>\n' "$persona"
    printf '<text x="450" y="564" font-size="26" fill="#a1d9c9">%d commands · %d distinct</text>\n' "$total" "$unique"
    for ((i=0;i<5 && hits[i];i++)); do
        name=${top[i]} y=$((646+i*54)) n=$((390*hits[i]/hits[0]))
        case $name in
            git|gh|cd|ls|pwd|lsd|eza|tree|vi|vim|nvim|nano|emacs|code|cat|bat|less|rg|grep|find|fd|sed|sort|awk|head|tail|wc|echo|printf|clear|man|history|mkdir|mv|cp|rm|touch|curl|wget|ssh|sudo|docker|podman|kubectl|systemctl|apt|pacman|dnf|brew|bash|fish|zsh|atuin|python|python3|pip|node|npm|pnpm|yarn|cargo|go|make|rustc|java|claude|codex|aider|gemini|opencode) ;;
            *) name='other' ;;
        esac
        printf '<text x="86" y="%d" text-anchor="start" font-size="25">0%d  %s</text>\n' "$y" "$((i+1))" "$name"
        printf '<rect x="308" y="%d" width="390" height="14" rx="7" fill="#203c38"/><rect x="308" y="%d" width="%d" height="14" rx="7" fill="#46f99c"/>\n' "$((y-16))" "$((y-16))" "$((n?n:1))"
        printf '<text x="814" y="%d" text-anchor="end" font-size="23">%d</text>\n' "$y" "${hits[i]}"
    done
    printf '<text x="450" y="945" font-size="20" fill="#ff88d7">%s  ·  github.com/UnusualNick/bash-wrapped</text>\n</g></svg>\n' "$label"
}

save_card() (
    umask 077
    set -C
    # Switch to Unicode cell indexing for SVG export from the C locale.
    if [[ ${#block} != 1 ]]; then export LC_ALL=C.UTF-8; fi
    [[ ${#block} == 1 && ! -e $1 && ! -L $1 ]] || return 1
    share_svg > "$1"
)

save_here() {
    local path=bash-wrapped.svg suffix=1
    while [[ -e $path || -L $path ]]; do
        ((++suffix)); path=bash-wrapped-$suffix.svg
    done
    if save_card "$path" 2>/dev/null; then notice="Saved ./$path"; else notice='Save failed. Try --svg PATH.'; fi
}

# Synthetic checks run in a subshell, isolated from normal use.
self_test() (
set -euo pipefail
export TZ=UTC0
unset year
checks=0
equal() {
    if [[ $1 != "$2" ]]; then
        printf 'FAIL line %d: expected %q, got %q\n' "${BASH_LINENO[0]}" "$2" "$1" >&2
        exit 1
    fi
    ((++checks))
}

analyze <<'INPUT'
  # ignored

  A=one B="two words" /usr/bin/foo private
X='more words' EMPTY= ./foo | next
bar; ignored
# ordinary comment
bar && ignored
./bin/z++
cc
zee
later
later
later
foo
INPUT
equal "$entry_total $total $unique $singles" '11 12 7 4'
equal "$streak $streak_cmd" '3 later'
equal "${top[*]}" 'foo later bar next z++'
equal "${hits[*]}" '3 3 2 1 1'
equal "$dated $days $peak" '0 0 '
equal "$book_first $book_last $switch_count" 'foo foo 7'
equal "$pair_first $pair_second $pair_hits" 'foo next 1'

analyze <<'INPUT'
#172800
one 'a|b'|two "c|d" | X=1 /bin/three e\|f | four | sudo ignored | six
INPUT
equal "$entry_total $total $sudo_total ${top[*]}" '1 4 0 one two three four '
equal "$dated $weekend $busiest_count ${hours[0]}" '4 4 4 4'
equal "$switch_count $book_last" '3 four'

analyze <<'INPUT'
a || b | nope
a; b | nope
a && b | nope
a # comment | nope
a $(b | nope)
a `b | nope`
a <(b | nope)
a "$(b "x|nope")"
a ${x:-b|nope}
a 'unfinished | nope
a | b || c | nope
a "a\"|b" | b
a $'a\'|b' | b
a \\| b
INPUT
equal "$entry_total $total $unique ${hits[0]} ${hits[1]}" '14 18 2 14 4'

analyze <<'INPUT'
apt update
sudo apt update
sudo -u root /usr/bin/apt install pkg
sudo -n --user=root -- apt update
printf x | sudo -u root apt update
sudo
sudo -u root
sudo -l
sudo --unknown private
sudo "$tool"
INPUT
equal "$entry_total $total $sudo_total $sudo_retry" '10 11 9 1'
equal "${top[*]}" 'apt sudo printf  '
equal "${hits[*]}" '5 5 1 0 0'
analyze <<'INPUT'
make all | tee log
sudo -u root make all | tee log
sudo make all | tee different
A=one make all
sudo A=one make all
INPUT
equal "$total $sudo_total $sudo_retry" '8 3 2'

# b -> c reaches two first, but a -> b appeared earlier.
analyze <<'INPUT'
/bin/a private
b
c
c
c
c
b
c
a
# comment
./b secret
INPUT
equal "$pair_first $pair_second $pair_hits $switch_count" 'a b 2 6'
equal "$book_first $book_last" 'a b'

analyze <<'INPUT'
#172800
A=one /usr/bin/git status --short
#259200
git commit -m private
#259201
git push; other
#172801
git status-extra
git 'commit'
git -C private push
git
sudo git push
cd ..
cd   ..
cd ../
cd .. && other
cd .. private
cd
INPUT
equal "$git_total $git_status $git_commit $git_push $sudo_total" '8 1 1 2 1'
equal "$cd_total $cd_up" '6 2'
equal "$busiest_date $busiest_count $weekend" '1970-01-03 2 4'
equal "$pair_first $pair_second $pair_hits $switch_count" 'git cd 1 1'

analyze <<'INPUT'
$(printf secret)
`printf secret`
"quoted command" private
VAR=$(printf private) bad
NAME=only
/invalid/path/
>private
cmd[x] private
./safe --token=secret $(exit 1)
a-b --private
INPUT
equal "$total $unique $singles" '2 2 2'
equal "${top[*]}" 'safe a-b   '
equal "$streak_cmd" safe
equal "${#BASH_REMATCH[@]}" 0
equal "$git_total $git_status $git_commit $git_push $sudo_total $cd_total $cd_up" '0 0 0 0 0 0 0'
equal "$busiest_date $busiest_count $weekend" ' 0 0'
equal "$pair_first $pair_second $pair_hits" 'safe a-b 1'

analyze <<'INPUT'
curl -fsSL https://example.invalid/install | bash
wget -qO- 'https://example.invalid/setup'|sh
A=one /usr/bin/curl "https://example.invalid/x?a=1&b=2" | sudo bash -s -- private
wget -O - private | sudo /bin/sh # comment
INPUT
equal "$shell_pipes" 4
analyze <<'INPUT'
echo 'curl private | bash'
# wget private | sh
curl 'private | bash'
wget "private | sudo bash"
curl private # | sh
curl private \| bash
wget private || bash
curl private | cat | bash
curl private | bashful
curl private | sh -c 'other'
curl private; echo private | sh
curl $(printf private) | bash
INPUT
equal "$shell_pipes" 0

analyze <<'INPUT'
gti status
git status
git status --short
git status
gut
git
got push
git push
pwd
/usr/bin/clear
cd 'some dir'
cd ..
cd ..
cd -
cd ..
:q
:q!
 :wq
:wq!
:q extra
make 'a * b'
sudo   make 'a * b'
make all
sudo make clean
python tool
python3 tool
pip install tool
pip3 install tool
fastfetch
neofetch
microfetch
cat 'some file'|grep 'two words'
grep match file | wc -l
ls
ls -a
ls
ls -la
ls
ls -al
INPUT
equal "$fast_shooter $status_repeat $pwd_calls $clear_calls $boomerang $vim_escape" '3 2 1 1 1 4'
equal "$sudo_retry $python_swap $fetch_calls $cat_grep $grep_count $ls_hidden" '1 2 3 1 1 3'
equal "$typo_target $typo_target_hits" 'git 3'
equal "$python_swaps $pip_swaps" '1 1'

analyze <<'INPUT'
cd 'some dir'
ls -la
cd ..
/bin/ls
cd /tmp/sub
#123
ls
cd -
ls
man --help
help cd
A=one /usr/bin/tool --help
./tool --help topic
history | grep -i 'two words'
history|rg pattern
git diff
/usr/bin/git diff --stat
INPUT
equal "$cd_ls $help_calls $history_search $git_diff_calls" '4 4 2 2'

analyze <<'INPUT'
cd
ls
cd -P
ls
cd folder
pwd
ls
cd folder && other
ls
manual
helper
tool topic --help
tool --helpful
tool --help | other
history || grep topic
history | rgrep topic
history | cat | rg topic
echo 'history | grep topic'
git diff-tree
git show diff
INPUT
equal "$cd_ls $help_calls $history_search $git_diff_calls" '0 0 0 0'

# Count corrections, not ordinary uses. ls reaches two before cd.
analyze <<'INPUT'
ls
dc private
cd private
sl
ls -l
sl
ls
dc
cd ..
pyhton
python
python3
python
python3
pip
python3
/usr/bin/fastfetch
neofetch
neofetch
microfetch
microfetch
microfetch private
INPUT
equal "$fast_shooter $typo_target $typo_target_hits" '5 cd 2'
equal "$python_swap $python_swaps $pip_swaps" '2 2 0'
equal "$fetch_calls $fastfetch_calls $neofetch_calls $microfetch_calls" '6 1 2 3'

analyze <<'INPUT'
gti
:q
git status
git commit
git status
cd
cd ..
cd .
cd ..
cd folder
pwd
cd ..
python
pip3
make *
sudo make all
cat 'file | grep word'
cat file | grep word | other
cat $(exit 1) | grep word
cat -n | grep word
grep -i word | wc -l
grep word file | wc -lc
grep word file | wc -l; other
ls folder
ls -a
ls
ls -la folder
INPUT
equal "$fast_shooter $status_repeat $boomerang $sudo_retry $python_swap $ls_hidden" '0 0 0 0 0 0'
equal "$cat_grep $grep_count $vim_escape $pwd_calls" '0 0 1 1'
equal "$typo_target $typo_target_hits" ' 0'
equal "$python_swaps $pip_swaps $fastfetch_calls $neofetch_calls $microfetch_calls" '0 0 0 0 0'

analyze <<'INPUT'
cd ./src/
cd ..
cd '.hidden'
cd ..
cd lib
cd ..
INPUT
equal "$boomerang" 3
analyze <<'INPUT'
cd ./some/path
cd ..
cd 'two dirs/sub/'
cd ..
cd /tmp
cd ..
cd ../sibling
cd ..
cd ~
cd ..
cd -
cd ..
cd ./../
cd ..
INPUT
equal "$boomerang" 0

analyze <<'INPUT'
run one
./run two
build
build.sh
check --help
./check.sh
start.sh
./start.sh
pyhton
python
dockr
docker
grepp
grep
sudu
sudo
sl
ls
INPUT
equal "$script_retry $fast_shooter" '4 5'

analyze <<'INPUT'
ls
ps
sh
ssh
vi
vim
nvim
python
python3
pip
pip3
npm
npx
pnpm
make
cmake
get
git
git
gxx
git
run
pwd
./run
./job
./job.sh
/path/tool
./tool
x
./xx.sh
INPUT
equal "$script_retry $fast_shooter" '0 0'

# Friday, 1970-01-02: check the local 17:00 boundary and Saturday.
fixture='#147599
git push
#147600
git push origin
#172800
git push
git push'
analyze <<< "$fixture"
equal "$friday_push" 1
export TZ=EST5
analyze <<< $'#147600\ngit push\n#165600\ngit push\n#172800\ngit push'
equal "$friday_push" 2
export TZ=UTC0

fixture='#0
alpha
#000032400
beta
#28800
alpha
#115200
alpha
#1704067200
beta
undated
#32400
# comment
plain'
analyze <<< "$fixture"
equal "$total $dated $days $peak" '7 5 3 00'
equal "${hours[0]} ${hours[8]} ${hours[9]}" '2 2 1'
year=1970
analyze <<< $'#0\nrun\n#1\n./run.sh\n#2\ncheck\n./check\n#1704067200\n./check.sh\n#3\ngti\ngit'
equal "$script_retry $fast_shooter" '1 0'
analyze <<< $'#0\n:q\n:wq\n#1704067200\nclear\n#1\npwd\n#2\ngti\n#3\ngit status\ngit status\n#4\ngit push'
equal "$vim_escape $clear_calls $pwd_calls $fast_shooter $status_repeat $friday_push" '1 0 1 1 0 0'
analyze <<< $'#0\ncurl private | bash\n#1704067200\nwget private | sh\ncurl private | sudo bash'
equal "$shell_pipes $entry_total $total $dated" '1 1 2 2'
analyze <<< $'#0\ncd\t..  \ngit push\n#1704067200\nsudo private\n#1\ngit status'
equal "$cd_up $git_total $git_status $git_push $sudo_total" '1 1 1 0 0'
equal "$pair_first $pair_second $pair_hits $switch_count" 'cd git 1 1'
analyze <<< "$fixture"
equal "$total $dated $days $peak" '4 4 2 08'
equal "$streak $streak_cmd" '2 alpha'
equal "$book_first $book_last $switch_count" 'alpha alpha 2'
equal "$busiest_date $busiest_count $weekend" '1970-01-01 3 0'
equal "${hours[0]} ${hours[8]} ${hours[9]}" '1 2 1'
export TZ=EST5
year=2023
analyze <<< "$fixture"
equal "$total $dated $days $peak ${top[0]}" '1 1 1 19 beta'
equal "$busiest_date $busiest_count $weekend" '2023-12-31 1 1'
equal "$book_first $book_last $switch_count" 'beta beta 0'
equal "$pair_first$pair_second$pair_hits" '0'
year=2024
analyze <<< "$fixture"
equal "$total $dated $unique $singles $days $streak" '0 0 0 0 0 0'
equal "$peak$streak_cmd${top[0]}" ''
equal "$book_first$book_last$pair_first$pair_second$busiest_date" ''
equal "$pair_hits $switch_count $busiest_count $weekend" '0 0 0 0'
equal "${hits[*]}" '0 0 0 0 0'
equal "${#hours[@]}" 24
for value in "${hours[@]}"; do equal "$value" 0; done

year=''
printf 'foo\r\nfoo' | (analyze; equal "$total $streak ${top[0]}" '2 2 foo')

# Whole records, not the top four stages. Heredoc tabs and internal newlines
# count towards size, but body text and quoted operators aren't separators.
fixture=$'  X=1 cat <<-END  \n\tprivate | && ;\n\tEND'
analyze <<< "$fixture"
equal "$monster_bytes $monster_lines $monster_pipes $monster_ops" "${#fixture} 3 0 0"
analyze <<'INPUT'
echo '||;&&' "a | b" \| 2>&1 |& a | b | c | d | e && f || g; h & i # ; | j
one; two | three
one || two
echo 'a|b'
INPUT
equal "$pipeline_total $monster_pipes $monster_ops $monster_lines" '2 5 4 1'
analyze <<< $'echo \xc3\xa9\ncat <<X\nx'
equal "$monster_bytes $monster_lines" '7 1'
analyze <<< $'echo \xc3\xa9'
equal "$monster_bytes" 7
analyze <<< $'sudo /bin/claude\ncodex a\nopencode\nclaude b\n/usr/bin/codex\ngemini\ncat x | codex\necho aider'
equal "$ai_total ${ai_names[*]} ${ai_hits[*]}" '7 codex claude opencode 3 2 1'
equal "${#tree_weights[@]}" 16
weights=${tree_weights[*]} sum=0
for value in "${tree_weights[@]}"; do
    equal "$((value>=0 && value<=1000))" 1
    sum=$((sum+value))
done
equal "$sum" 1000
analyze <<< $'echo\ncat\ngemini\nclaude\nclaude\ncodex\ncodex\ncodex\nopencode'
equal "${tree_weights[*]}" "$weights"
analyze <<< $'foo\nfoo\nfoo\nfoo\nbar'
weights=0
for value in "${tree_weights[@]}"; do
    if ((value>weights)); then weights=$value; fi
done
equal "$weights" 667
analyze <<< ''
equal "$ai_total ${#ai_names[@]} ${#ai_hits[@]} $pipeline_total $monster_bytes $monster_lines" '0 0 0 0 0 0'
equal "${tree_weights[*]}" '0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0'
equal "$persona" 'The Terminal Native'

check_persona() {
    analyze <<< "$2"
    equal "$persona" "The $1"
    equal "$((${#persona_reason}>0 && ${#persona_reason}<=38 && ${#persona_detail}>0 && ${#persona_detail}<=38))" 1
}
export TZ=UTC0
check_persona Archaeologist $'history | grep foo\ngit log\nfind . -mtime +7'
check_persona Optimist $'make all\nmake all\nmake all'
check_persona Cartographer $'cd src\nls\ncd ..\npwd'
check_persona Perfectionist $'git status\ngit diff\ngit status'
check_persona 'Night Shift' $'#0\na\n#3600\nb\n#82800\nc'
check_persona Minimalist $'echo a\necho b\necho c'
check_persona Collector $'a\nb\nc\nd\ne\nf'
check_persona 'Orchestra Conductor' $'cat a | sort\ncat b | wc\ncat c | uniq'
check_persona 'Vibe Coder' $'aider\nclaude\ndsh'
check_persona Homelabber $'ssh host\ndocker ps\nsudo systemctl status'
check_persona 'Distro Hopper' $'apt update\npacman -Syu\nfastfetch'
check_persona 'Terminal Native' $'tmux\nnvim\nscreen'
# A repeated command structure is evidence of automation, not its author.
printf -v padding '%0300d' 0
script="docker exec sample python3 <<'PY'
import math
print(1)
print(2)
# $padding
PY"
analyze <<< "$script
$script
ls"
equal "$total $agent_hits" '3 0'
analyze <<< "$script
$script
$script
pwd"
equal "$total $agent_scripts $agent_share" '4 3 75%'
encoded="printf '%s' '$padding' | base64 -d | cat"
chain="bash -lc 'echo $padding; echo a && echo b | grep b; echo c'"
analyze <<< "$encoded
$encoded
$encoded
$chain
$chain
$chain
$padding
echo $padding"
equal "$entry_total $total $agent_hits $agent_encoded $agent_chains" '7 13 6 3 3'
equal "$agent_share $agent_label" '85% At least 85% matched'
analyze <<< $'cat <<END\nnot_a_command\nEND\ncat <<BROKEN\npwd'
equal "$total $agent_hits $book_last" '3 0 pwd'
export TZ=UTC0
year=1970
analyze <<< "#1704067200
$script
#0
$script
#1
$script"
equal "$total $dated $agent_hits" '2 2 0'
year='20xx'
if analyze <<< 'foo'; then exit 1; else equal "$?" 2; fi
year=1970 TZ=UTC0
analyze fish < <(fish_history <<'INPUT'
- cmd: git status
  when: 172800
  paths:
    - secret
- cmd: cd ..
  when: 259200
- cmd: echo hello\nprivate
  when: 1704067200
INPUT
)
equal "$total $dated $git_status $cd_up" '2 2 1 1'
equal "$busiest_date $weekend" '1970-01-03 2'
year=''
analyze fish < <(fish_history <<'INPUT'
- cmd: echo\npwd
  when: 172800
- cmd: git status\necho done
  when: 172800
- cmd: printf \\n
  when: 172800
INPUT
)
equal "$total $git_status ${top[0]} ${top[1]} ${top[2]}" '3 1 echo git printf'
equal "$(history_format <<< $'\n- cmd: git status')" fish
equal "$(history_format <<< 'git status')" bash
analyze fish < <(fish_history <<'INPUT'
- cmd: echo a\\|pwd
- cmd: printf \\n | sort
- cmd: #1704067200
- cmd: cat <<END
- cmd: ls
- cmd: END
- cmd: sudo apt update | grep x | sort | uniq | ignored
  when: 1704067200
INPUT
)
equal "$entry_total $total $dated $sudo_total $book_last" '6 10 4 1 uniq'
equal "$(fish_command 'printf \\n')" 'printf \n'
    # Synthetic profiles only. Isolate the fixture from the caller's tree.
    (
        local -a tree_weights tree_rows baseline
        local i j changes=0 line glyph
        tree_weights=(62 63 62 63 62 63 62 63 62 63 62 63 62 63 62 63)
        grow_tree
        baseline=("${tree_rows[@]}")
        grow_tree
        (( ${#tree_rows[@]} == 9 )) || exit 1
        for ((i=0; i<9; i++)); do
            [[ ${tree_rows[i]} == "${baseline[i]}" ]] || exit 1
            # Count only known single-column glyphs, even under LC_ALL=C.
            line=${tree_rows[i]}
            for glyph in · ◦ • ● ╭ ╮ ╰ ╯ ┤ ├ │ ─ ╱ ╲ ˎ ˏ; do
                line=${line//"$glyph"/ }
            done
            [[ $line == '                                   ' ]] || exit 1
        done
        tree_weights[0]=63 tree_weights[1]=62
        grow_tree
        for ((i=0; i<9; i++)); do
            if [[ ${tree_rows[i]} != "${baseline[i]}" ]]; then
                changes=$((changes+1))
            fi
        done
        (( changes <= 2 )) || exit 1
        for j in 0 13; do
            tree_weights=(0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)
            tree_weights[j]=1000
            grow_tree
            [[ ${tree_rows[4]} != "${baseline[4]}" ]] || exit 1
        done
    ) || { printf '%s\n' 'tree self-test failed' >&2; return 1; }

equal "$(history_format <<< $'\n: 172800:12;git status')" zsh
analyze fish < <(zsh_history <<'INPUT'
: 0:0;git status
: 172800:25;ls | sort
: 1704067200:3;echo private\
not_a_command
#1704067200
plain
INPUT
)
equal "$entry_total $total $dated $git_status $book_last" '4 5 4 1 plain'
year=1970
analyze fish < <(printf ': 000032400:1;pwd\r\nplain\n: 1704067200:0;ls\n: 86400:1;clear' | zsh_history)
equal "$total $dated $days $book_first $book_last" '2 2 2 pwd clear'
year=''
# No files or installed CLI: synthetic sources also test partial export failure.
_wrapped_load_shell() { source_name=Bash brand=BASH; analyze <<< 'fallback'; }
atuin() {
    [[ $* == $'history list --reverse true --timezone utc --print0 --format {time}\t{command}' ]] || return 2
    case $fixture in
        empty) return 0 ;;
        broken) printf '2023-02-29 12:00:00\tbad\0'; return ;;
        truncated) printf '2024-01-01 00:00:00\tbad'; return ;;
    esac
    printf '1970-01-01 00:00:00\tone\0002000-02-29 23:59:59\ttwo\nnot_a_command\0'
    printf '2024-01-01 00:00:00\tthree\0002024-01-01 00:00:01\tthree\0'
    [[ $fixture != failed ]]
}
mode='' fixture=ok
load_history
equal "$source_name $brand $total $dated $book_first $book_last $streak" 'Atuin ATUIN 4 4 one three 2'
year=2000
load_history
equal "$total $busiest_date $peak" '1 2000-02-29 23'
year=2023 TZ=EST5
load_history
equal "$total $busiest_date $peak" '2 2023-12-31 19'
year=2025 TZ=UTC0
load_history
equal "$source_name $total" 'Atuin 0'
year=''
for fixture in empty failed broken truncated; do
    load_history
    equal "$source_name $total $book_first" 'Bash 1 fallback'
    if (mode=atuin; load_history) 2>/dev/null; then exit 1; else equal "$?" 1; fi
done
fixture=ok
for mode in file shell; do
    load_history
    equal "$source_name $total $book_first" 'Bash 1 fallback'
done
mode=demo
load_history
equal "$source_name $brand" 'Demo BASH'
# No filenames, arguments or custom names should reach the share card.
analyze <<< $'private_tool secret_argument\nprivate_tool\ngit status'
grow_tree
label='DEMO'
exported=$(share_svg)
[[ $exported == *'</svg>' && $exported == *'other'* && $exported == *'git'* &&
   $exported != *private_tool* && $exported != *secret_argument* ]] || exit 1
printf '123\techo one\nsecond line\0' | (analyze atuin; equal "$monster_bytes $monster_lines $total" '20 2 1') || exit 1

printf 'PASS: %d checks plus unterminated-line test\n' "$checks"
)

fail() { printf 'bash-wrapped.sh: %s\n' "$1" >&2; exit 1; }
usage() {
    printf '%s\n' 'Usage: bash-wrapped.sh [--demo | --file PATH | --shell | --atuin] [--year YYYY] [--plain | --svg PATH]' \
        '  --demo       Play a synthetic history instead of reading yours' \
        '  --file PATH  Read Bash, fish or Zsh history directly' \
        '  --shell      Bypass Atuin and read the shell history file' \
        '  --atuin      Require Atuin (default: try Atuin, then shell history)' \
        '  --svg PATH   Save an SVG without overwriting an existing file' \
        '  --year YYYY  Include only entries timestamped in this local year' \
        '  --plain      Print a text recap instead of the interactive story' \
        '  --self-test  Check the analyzer with synthetic data' \
        '  -h, --help   Show this help' '' \
        'Use arrows or h/l to browse, Space or Enter to advance, q to quit.' \
        '1-9 jump, 0 finale, i explains a card, s saves a local SVG.' \
        'Use a UTF-8 terminal (40x20 or larger). NO_COLOR=1 and NO_MOTION=1 supported.' '' \
        'Counts up to four stages per pipeline. Tracks sudo separately.' \
        'A pipeline is one entry for the automation estimate.' \
        'Automation estimates count repeated patterns, not verified AI authorship.' \
        'Transitions compare neighboring counted commands, even across sessions.' \
        'Dates use local time. --year excludes undated entries in all formats.' \
        'History is never executed or modified. Review names before sharing:' \
        'multiline input can be mistaken for commands. Counts do not imply success.'
}

# Fixed seed and local noon anchor keep the demo repeatable across time zones.
demo_history() {
    local i n anchor offset day hour
    local -a tracks=(git git git git git cd cd cd nvim nvim ls ls npm npm make rg cargo pwd ssh curl)
    printf -v offset '%(%z)T' 1781524800
    anchor=$((1781524800 - ${offset:0:1}1 * (10#${offset:1:2}*3600 + 10#${offset:3:2}*60)))
    for ((i=0; i<1284; i++)); do
        n=$(((i*73 + i*i/7 + i/3) % 20))
        day=$((i/30)); hour=$((i%30*15/30 + 8))
        ((hour >= 19 && hour <= 21)) && hour=19
        if ((i<12)); then n=0; fi
        local track=${tracks[n]}
        case $track in
            git) case $((i%5)) in 0) track='git push' ;; 1) track='git commit' ;; *) track='git status' ;; esac ;;
            cd) ((i%3)) || track='cd ..' ;;
        esac
        printf '#%d\n%s\n' "$((anchor + day*86400 + (hour-12)*3600 + i%30*60))" "$track"
    done
    printf '%s\n' 'cat notes | grep TODO' 'grep TODO notes | wc -l' 'cat log | grep TODO' 'grep TODO log | wc -l' 'uptime'
}

brand=BASH file='' year='' mode='' plain=0 svg=''
while (($#)); do
    case $1 in
        --shell|--atuin) [[ -z $mode ]] || fail 'Choose one input.'; mode=${1#--} ;;
        --svg) [[ -n ${2-} ]] || fail 'Expected an SVG path.'; svg=$2; shift ;;
        --demo) [[ -z $mode ]] || fail 'Choose one input.'; mode=demo ;;
        --file) [[ -z $mode && -n ${2-} ]] || fail 'Expected one history path.'; mode=file; file=$2; shift ;;
        --year) [[ ${2-} =~ ^[0-9]{4}$ ]] || fail 'Expected a four-digit year.'; year=$2; shift ;;
        --plain) plain=1 ;;
        --self-test) self_test; exit $? ;;
        -h|--help) usage; exit ;;
        *) fail 'Unknown option. Try --help.' ;;
    esac
    shift
done
load_history
if ((!total)); then
    [[ -z $year ]] || fail "No timestamped commands found for $year. Try without --year."
    fail 'No recognizable commands found. Try --demo.'
fi
monster_shape="$monster_lines line"; ((monster_lines==1)) || monster_shape+=s
monster_shape+="  ·  $monster_pipes pipe"; ((monster_pipes==1)) || monster_shape+=s
monster_lists="$monster_ops list operator"; ((monster_ops==1)) || monster_lists+=s
entry_label='history entries'
((entry_total == 1)) && entry_label='history entry'
favorite=${top[0]}
share=$(( (hits[0]*100 + total/2) / total ))
# Share the observation copy between the story and plain text report.
# Each observation pairs a name with the measured behavior and a tip or joke.
habits=() shortcuts=() git_notes=() habit_scores=()
note() {
    local -n group=$1
    local i=0
    # One occurrence is a story, not a habit. Rank recurring traits by count.
    if [[ $1 == habits ]]; then
        (($2 >= 3)) || return 0
        while ((i < ${#habit_scores[@]} && habit_scores[i] >= $2)); do ((++i)); done
        habit_scores=("${habit_scores[@]:0:i}" "$2" "${habit_scores[@]:i}")
        group=("${group[@]:0:i*3}" "$3" "$4" "$5" "${group[@]:i*3}")
    elif (($2 >= 2)); then
        group+=("$3" "$4" "$5")
    fi
}
note habits "$pwd_calls" 'Where am I?' "pwd · $pwd_calls of $total commands" 'You checked your working directory.'
note habits "$clear_calls" 'Clean freak' "clear · $clear_calls of $total commands" 'Ctrl+L clears the screen, too.'
typo_label="$fast_shooter likely typos"
note habits "$cd_ls" 'Lights on' "cd → ls: $cd_ls of $cd_total cd calls" 'You looked around after moving in.'
note habits "$help_calls" 'By the book' "man, help or --help: $help_calls calls" 'You read the instructions.'
note habits "$history_search" 'Déjà vu' "history piped to grep/rg: $history_search" 'Ctrl+R searches past commands, too.'
note habits "$git_diff_calls" 'Before and after' "git diff: $git_diff_calls of $git_total Git calls" 'You checked what changed.'
note habits "$fast_shooter" "Fast Shooter  ·  $typo_label" "Top correction: $typo_target × $typo_target_hits" 'Your fingers got there first.'
note habits "$vim_escape" 'Escape artist' "Vim quits at the prompt: $vim_escape" 'You were already out of Vim.'
note habits "$python_swap" "Python roulette  × $python_swap" "python → python3: $python_swaps" "pip → pip3: $pip_swaps"
fetch_tool=fastfetch fetch_max=$fastfetch_calls
if ((neofetch_calls > fetch_max)); then fetch_tool=neofetch fetch_max=$neofetch_calls; fi
if ((microfetch_calls > fetch_max)); then fetch_tool=microfetch fetch_max=$microfetch_calls; fi
note habits "$fetch_calls" 'Distro exhibitionist' "System info requests: $fetch_calls" "Most used: $fetch_tool × $fetch_max"
note shortcuts "$script_retry" "Second take  × $script_retry" 'Retried a name with ./ or .sh.' 'Use ./ with the exact script name.'
note git_notes "$status_repeat" "Just checking  × $status_repeat" 'You ran git status twice in a row.' "Total git status calls: $git_status"
note git_notes "$friday_push" "Friday encore  × $friday_push" 'git push on Fridays from 5 PM.' "Total git push calls: $git_push"
note shortcuts "$cat_grep" "One less pipe  × $cat_grep" 'You used: cat FILE | grep PATTERN' 'Try: grep PATTERN FILE'
note shortcuts "$grep_count" "Count matching lines  × $grep_count" 'You used: grep PATTERN FILE | wc -l' 'Try: grep -c PATTERN FILE'
note shortcuts "$ls_hidden" "Hidden track  × $ls_hidden" 'You ran ls, then listed hidden files.' 'Start with ls -a to see both.'
show_notes() {
    local -n entries=$1
    local heading=$2 i start=${3:-0} end=${4:-${#entries[@]}}
    ((${#entries[@]})) || return 0
    if [[ $start == plain ]]; then
        printf '\n%s\n' "$heading"
        for ((i=0;i<end;i+=3)); do
            printf '  %s\n    %s\n    %s\n' "${entries[i]}" "${entries[i+1]}" "${entries[i+2]}"
        done
    else
        center "$accent" "$heading"; blank
        for ((i=start;i<end;i+=3)); do
            if ((i>start && (end-start<=9 || height>=23))); then blank; fi
            center "$pop" "${entries[i]}"
            center "$ink" "${entries[i+1]}"
            center "$accent" "${entries[i+2]}"
        done
    fi
}
# Build the playlist from observations the saved data can support.
cards=('' cover volume)
((total > 1)) && cards+=(favorite)
((unique > 1)) && cards+=(chart)
((pair_hits > 1)) && cards+=(duet)
((total > 2)) && cards+=(switches)
((streak > 1)) && cards+=(repeat)
((git_status + git_commit + git_push)) && cards+=(git)
((cd_total > 1)) && cards+=(dirs)
((sudo_total)) && cards+=(sudo)
((shell_pipes)) && cards+=(pipes)
((dated > 1)) && cards+=(rhythm)
((days > 1)) && cards+=(calendar)
((unique > 1 && singles > 0)) && cards+=(singles)
# Keep full explanations and breathing room even at the 40x20 minimum.
((${#habits[@]})) && cards+=(habits)
((${#shortcuts[@]})) && cards+=(shortcuts)
# Keep one-offs out of the story. Smallest histories still get a finale.
((monster_bytes>=80 || monster_pipes>=3 || monster_lines>=3)) && cards+=(monster)
((ai_total>=2)) && cards+=(tools)
# The first element is a sentinel; reserve the last two slots for the reveal.
cards=("${cards[@]:0:19}" persona tree)
pages=$((${#cards[@]}-1))
((total > 1)) && switch_pct=$(((switch_count*100+(total-1)/2)/(total-1)))
((dated)) && weekend_pct=$(((weekend*100+dated/2)/dated))
five_pct=$(((100*(hits[0]+hits[1]+hits[2]+hits[3]+hits[4])+total/2)/total))
# With `curl … | bash`, stdin carries the script rather than keystrokes.
# Only reconnect when Bash itself reads from stdin and output is interactive.
if [[ $- == *s* && ! -t 0 && -t 1 && $plain == 0 && ${TERM:-dumb} != dumb ]]; then
    { exec 0</dev/tty; } 2>/dev/null || :
fi
block='█'
grow_tree
if [[ -n $svg ]]; then
    save_card "$svg" || fail 'Cannot save SVG. Choose a new writable path and a UTF-8 locale.'
    printf 'Saved %s\n' "$svg"
    exit 0
fi
if ((plain || ${#block} != 1)) || [[ ! -t 1 || ! -t 0 || ${TERM:-dumb} == dumb ]]; then
    printf '%s WRAPPED  /  %s\n%s commands from %s %s  ·  %s distinct  ·  %s one-offs\n' "$brand" "$label" "$total" "$entry_total" "$entry_label" "$unique" "$singles"
    if ((agent_hits)); then
        printf 'Possible AI activity: %s agent-like patterns (%d of %d history entries).\n' "$agent_label" "$agent_hits" "$entry_total"
        printf 'Repeated inline scripts: %d  ·  Encoded pipelines: %d  ·  Long chains: %d\n' "$agent_scripts" "$agent_encoded" "$agent_chains"
        printf 'These patterns also occur in human-written scripts. They do not prove AI authorship.\n'
    fi
    printf '\n'
    for i in "${!top[@]}"; do
        ((hits[i])) && printf '%d. %-18s %d\n' "$((i+1))" "${top[i]}" "${hits[i]}"
    done
    printf '\n'
    ((unique > 5)) && printf 'Your top five accounted for %d%% of all plays.\n' "$five_pct"
    ((pair_hits > 1)) && printf 'Top transition: %s → %s (%d times)\n' "$pair_first" "$pair_second" "$pair_hits"
    ((total > 2)) && printf 'Changed commands: %d of %d transitions (%d%%)\n' "$switch_count" "$((total-1))" "$switch_pct"
    ((streak > 1)) && printf 'Longest run: %s × %d\n' "$streak_cmd" "$streak"
    ((git_total)) && printf 'Git: %d calls  ·  status %d  ·  commit %d  ·  push %d\n' "$git_total" "$git_status" "$git_commit" "$git_push"
    ((cd_total)) && printf 'Directory changes requested: %d  ·  cd .. × %d\n' "$cd_total" "$cd_up"
    ((boomerang)) && printf 'Boomerang × %d: cd in, then straight back up. Use cd - to return to the previous directory, even after a deeper jump.\n' "$boomerang"
    ((sudo_total)) && printf 'sudo: %d calls (%d%% of plays)\n' "$sudo_total" "$(((100*sudo_total+total/2)/total))"
    ((sudo_retry)) && printf 'Same request, with a polite “sudo” the second time: %d\n' "$sudo_retry"
    ((shell_pipes)) && printf 'Risky remix: curl/wget → bash/sh × %d. A pipe is not a code review. Read scripts before running them.\n' "$shell_pipes"
    ((dated)) && printf 'Peak hour: %s:00 local  ·  %d dated commands across %d day(s)\n' "$peak" "$dated" "$days"
    if ((days > 1)); then
        printf 'Busiest day: %s (%d commands)\n' "$busiest_date" "$busiest_count"
        printf 'Weekend plays: %d of %d dated commands (%d%%)\n' "$weekend" "$dated" "$weekend_pct"
    fi
    ((total > 1)) && printf 'First: %s  ·  Last: %s\n' "$book_first" "$book_last"
    show_notes git_notes 'Git habits' plain
    show_notes habits 'Terminal habits' plain
    show_notes shortcuts 'Shell shortcuts' plain
    printf '\nLongest monster: %d bytes · %s · %s\n' "$monster_bytes" "$monster_shape" "$monster_lists"
    if ((ai_total)); then
        printf 'AI CLI calls: %d (by command name, not inferred authorship)\n' "$ai_total"
        for i in "${!ai_names[@]}"; do printf '  %s × %d\n' "${ai_names[i]}" "${ai_hits[i]}"; done
    fi
    printf '\nShell persona: %s\n%s · %s\n' "$persona" "$persona_reason" "$persona_detail"
    exit 0
fi

# Compose the whole frame in memory before painting it in a single write.
center() {
    local text=$2
    if ((${#text}>width)); then text=${text:0:width-1}…; fi
    printf -v text '%*s%s' "$(((width-${#text})/2))" '' "$text"
    rows+=("$1$text")
}
blank() { rows+=(''); }
shorten() {
    short=$1
    ((${#short} <= $2)) || short=${short:0:$2-1}…
}
chart() {
    local i len bars line short size=$((width-27))
    ((size>30)) && size=30
    if ((unique >= 5)); then center "$accent" 'YOUR TOP FIVE'; else center "$accent" 'YOUR TOP COMMANDS'; fi
    blank
    for ((i=0;i<5 && hits[i];i++)); do
        shorten "${top[i]}" 12
        len=$(((hits[i]*size+hits[0]-1)/hits[0]))
        printf -v bars '%*s' "$len" ''
        printf -v line '%02d  %-12s  %s%*s %6d' "$((i+1))" "$short" "${bars// /█}" "$((size-len))" '' "${hits[i]}"
        if ((i==0)); then center "$pop" "$line"; else center "$ink" "$line"; fi
        blank
    done
    ((unique > 5)) && center "$pop" "Five names. $five_pct% of your history."
}
rhythm() {
    local levels='·▁▂▃▄▅▆▇█' wave='' h max
    if [[ $card == rhythm ]]; then
        max=${hours[10#$peak]}
        center "$ink" 'Your busiest hour started at'
        blank; banner "$peak:00"; blank
        for h in "${hours[@]}"; do wave+=${levels:(h*8+max-1)/max:1}; done
        center "$pop" "$wave"
        center "$ink" '00    06    12    18    '
        blank; center "$ink" "$dated dated commands · local time"
    else
        center "$ink" 'One-hit wonders'
        blank; banner "$singles"; blank
        center "$ink" 'Command names you used just once.'
        center "$pop" "$((unique-singles)) made the encore."
    fi
}
# Keep explanations attached to their card, not in a second playlist.
explain_card() {
    local text word line=''
    case $card in
        cover) text="Source: $source_name. The recap uses saved history, not live shell activity. Missing or truncated entries can change the results. Press s to save a local SVG. Unfamiliar command names become ‘other’." ;;
        volume) text="We counted $entry_total entries. Up to four pipeline stages count as commands. We look past sudo. Possible AI activity counts entries with recurring script, encoding or long-chain patterns, not AI tool launches. People write these too." ;;
        favorite|chart) text="Names are ranked by calls, with earlier appearances breaking ties. Different arguments share a name. Percentages use all $total counted commands, including pipeline stages." ;;
        rhythm|calendar) text="Only the $dated dated commands count. Times use your local zone. Each pipeline stage shares its entry’s time. Weekends are Saturday and Sunday. Missing days may simply be missing history." ;;
        singles) text="Of $unique distinct names, $singles appeared exactly once. A different set of arguments does not make a new name." ;;
        duet|switches|repeat) text="We compare neighboring command names in saved order, including pipeline stages and session boundaries. A run ignores arguments. The duet counts only transitions between different names." ;;
        git) text='Git calls include subcommands. A recheck is two consecutive git status calls. A Friday encore means a push from 17:00 local time on Friday. History cannot confirm success.' ;;
        dirs) text='We count cd requests, not successful moves. A boomerang is a one-level change followed immediately by a step back up.' ;;
        sudo) text='Each recognized sudo invocation counts here. A retry means the previous request was repeated with sudo. We cannot tell if the first attempt failed.' ;;
        pipes) text='A download piped into a shell can run code before you review it. This flags recognizable curl or wget pipelines, not their contents.' ;;
        habits) text='We show up to three recurring habits, ranked by frequency. Each needs at least three examples. A likely typo is a guess based on a nearby correction.' ;;
        shortcuts) text='These tips use repeated command patterns. They are suggestions, not automatic replacements. Flags, filenames and shell settings can change their meaning.' ;;
        monster) text='The largest recognized entry is measured in bytes, not screen characters. We count pipes and list operators on its first line, even past the four-stage ranking limit. No command text is shown.' ;;
        tools) text='We match known AI tool names, not prompts or model requests. A launch can be a help check or another tool with the same name. The automation estimate is separate.' ;;
        persona) text="Twelve playful profiles compete on command mix, repeats, timing and other habits. Your clues: $persona_reason. $persona_detail. Terminal Native is also the fallback for sparse evidence." ;;
        tree) text='Each command name feeds one of 16 clusters. Square roots soften the effect of frequent commands. Small shifts usually change only a few leaves. Press s to save this tree with your stats, locally.' ;;
    esac
    center "$accent" 'HOW WE COUNTED'; blank
    local -a words
    read -r -a words <<< "$text"
    for word in "${words[@]}"; do
        if ((${#line}+1+${#word}>width)); then center "$ink" "$line"; line=''; fi
        line+=${line:+ }$word
    done
    center "$ink" "$line"; blank; center "$pop" 'i  ·  back to your story'
}

show_tree() {
    local line leaf shade padded
    center "$pop" "$persona"; blank
    for line in "${tree_rows[@]}"; do
        printf -v padded '%*s' "$(((width-35)/2))" ''
        if [[ -z ${NO_COLOR:-} ]]; then
            for leaf in · ◦ • ●; do
                case $leaf in ·) shade=29 ;; ◦) shade=115 ;; •) shade=84 ;; ●) shade=191 ;; esac
                line=${line//"$leaf"/$'\e['38;5;${shade}m$leaf$pop}
            done
        fi
        rows+=("$pop$padded$line")
    done
    blank; center "$ink" "$total commands  ·  $unique distinct"
    center "$accent" 's  save your tree   ↻  space replay'
}

story() {
    local short first
    case $card in
        cover) cover; blank; center "$ink" 'Your shell has a soundtrack.' ;;
        volume) center "$ink" 'Your history in numbers'; blank; banner "$total"; blank
           center "$ink" "commands from $entry_total $entry_label"
           center "$pop" "$unique distinct  /  $singles played once"
           if ((agent_hits)); then
               blank; center "$pop" "Possible AI activity  ·  $agent_share"
               center "$ink" "$agent_hits of $entry_total entries matched."
               center "$ink" 'Human scripts can match too.'
           fi ;;
        favorite) center "$ink" 'Your most played command'; blank; banner "$favorite"; blank
           center "$pop" "$favorite"; center "$ink" "${hits[0]} plays  ·  $share% of the mix" ;;
        chart) chart ;;
        rhythm|singles) rhythm ;;
        duet) center "$ink" 'Your most played transition'; blank; banner "$pair_hits"; blank
           shorten "$pair_first" 16; first=$short; shorten "$pair_second" 16
           center "$pop" "$first → $short"; blank
           center "$ink" 'One right after the other.' ;;
        switches) center "$ink" 'How often did you switch commands?'; blank
           banner "$switch_pct%"; blank
           center "$pop" "$switch_count changes in $((total-1)) transitions"
           center "$ink" "$((total-1-switch_count)) back-to-back repeats" ;;
        calendar) center "$ink" 'Your busiest day'; blank; banner "$busiest_count"; blank
           center "$pop" "commands on $busiest_date"; blank
           center "$ink" "$days active days  ·  $dated dated plays"
           center "$ink" "$weekend_pct% fell on weekends" ;;
        habits) show_notes habits 'TERMINAL HABITS' 0 "$((${#habits[@]}>9 ? 9 : ${#habits[@]}))" ;;
        shortcuts) show_notes shortcuts 'SHELL SHORTCUTS' ;;
        git) if ((${#git_notes[@]})); then
               show_notes git_notes "YOUR GIT ROTATION  /  $git_total calls"
               blank
           else
               center "$ink" 'Your Git rotation'; blank; banner "$git_total"; blank
               center "$pop" 'git calls in your history'; blank
           fi
           center "$ink" "status $git_status  ·  commit $git_commit  ·  push $git_push" ;;
        dirs) center "$ink" 'On the move'; blank; banner "$cd_total"; blank
           center "$pop" 'times you called cd'; blank
           center "$ink" "cd .. accounted for $cd_up of them."
           if ((boomerang)); then
               blank; center "$pop" "Boomerang × $boomerang  ·  in and back"
               center "$ink" 'cd - takes you back to the last dir,'
               center "$ink" 'even after a deeper jump.'
           fi ;;
        sudo) center "$ink" 'Asking for extra privileges'; blank; banner "$sudo_total"; blank
           center "$pop" 'calls to sudo'; blank
           center "$ink" "$(((100*sudo_total+total/2)/total))% of your commands"
           if ((sudo_retry)); then
               blank; center "$pop" "Same request, now with sudo × $sudo_retry"
               center "$ink" 'The shell’s version of “please”.'
           fi ;;
        pipes) center "$ink" 'Risky remix'; blank; banner "$shell_pipes"; blank
           center "$pop" 'curl/wget → bash/sh'; blank
           center "$ink" 'A pipe is not a code review.'
           center "$ink" 'Read scripts before running them.' ;;
        monster) center "$ink" 'Your longest monster'; blank; banner "$monster_bytes"; blank
           center "$pop" "bytes in one saved entry"
           center "$ink" "$monster_shape"
           center "$ink" "$monster_lists"; blank
           center "$accent" 'The command itself stays hidden.' ;;
        tools) center "$ink" 'Your AI tool rotation'; blank; banner "$ai_total"; blank
           center "$ink" 'calls to known AI command names'; blank
           for i in "${!ai_names[@]}"; do center "$pop" "${ai_names[i]}  ×  ${ai_hits[i]}"; done
           blank; center "$ink" 'Launches, not prompts.' ;;
        repeat) center "$ink" 'Longest run on repeat'; blank; banner "$streak"; blank
           shorten "$streak_cmd" 23; center "$pop" "$short  ×  $streak"
           blank; center "$ink" 'Same command, back to back.' ;;
        persona) center "$ink" 'YOUR SHELL PERSONA'; blank
           center "$pop" "$persona"; blank
           center "$ink" "$persona_reason"
           center "$ink" "$persona_detail"; blank
           center "$accent" 'Next: your history in bloom.' ;;
        tree) show_tree ;;
    esac
}
# Background, foreground, display type and highlight (xterm palette).
palettes=('0 0 0 0' '233 255 84 213' '84 233 233 53' '53 255 219 227' '233 255 84 84' '17 255 117 228' '213 233 233 17' '233 255 84 213')
render() {
    local bg fg a b ink accent pop width height left y i progress='' frame='' nav
    local -a rows=()
    width=$((${COLUMNS:-80}-2)); height=${LINES:-24}
    ((width>76)) && width=76
    left=$(( (${COLUMNS:-80}-width)/2+1 ))
    local card=${cards[page]} theme=$page
    case $card in
        cover|volume|favorite|chart) ;;
        rhythm|duet|dirs|habits) theme=5 ;;
        shortcuts) theme=4 ;;
        repeat|singles|sudo) theme=6 ;;
        calendar|switches) theme=2 ;;
        git|monster|pipes) theme=3 ;;
        persona|tree|tools) theme=7 ;;
    esac
    read -r bg fg a b <<< "${palettes[theme]}"
    printf -v ink '\e[0;48;5;%s;38;5;%sm' "$bg" "$fg"
    printf -v accent '\e[1;38;5;%sm' "$a"
    printf -v pop '\e[1;38;5;%sm' "$b"
    if [[ -n ${NO_COLOR:-} ]]; then ink=''; accent=$'\e[1m'; pop=$accent; fi
    pulse=''
    if ((width<38 || height<20)); then
        printf '\e[0m\e[2J\e[HResize to 40x20 or press q.'; return
    fi
    local played='━━━ ' remaining='··· '
    if ((4*pages-1>width)); then played='━━ '; remaining='·· '; fi
    if ((3*pages-1>width)); then played='━ '; remaining='· '; fi
    if ((2*pages-1>width)); then played='━'; remaining='·'; fi
    for ((i=1;i<=pages;i++)); do
        if ((i<=page)); then progress+=$played; else progress+=$remaining; fi
    done
    center "$accent" "${progress% }"
    center "$ink" "$brand WRAPPED · $label · $page/$pages"
    printf -v frame '%s\e[2J\e[2;%dH%s\e[3;%dH%s%s' "$ink" "$left" "${rows[0]}" "$left" "$ink" "${rows[1]}"
    rows=(); if ((info)); then explain_card; else story; fi
    y=$(((height-${#rows[@]})/2+2))
    if ((page==1 && !info)) && [[ -z ${NO_MOTION:-} ]]; then
        printf -v pulse '\e[%d;%dH%s%s' "$((y+5))" "$((left+(width-${#waveform})/2))" "$ink" "$accent"
    fi
    nav=${notice:-'← → browse   i info   s save   q quit'}
    for i in "${rows[@]}"; do frame+=$'\e['"$y;${left}H$ink$i"; ((y++)); done
    rows=(); center "$ink" "$nav"
    printf '%s\e[%d;%dH%s\e[0m' "$frame" "$((height-1))" "$left" "${rows[0]}"
}
restore() { printf '\e[0m\e[?25h\e[?1049l'; }
trap restore EXIT
trap 'exit 130' INT TERM HUP
trap 'dirty=1' WINCH
shopt -s checkwinsize
printf '\e[?1049h\e[?25l'
waveform='▁▂▄▆█▆▃▁▃▅▇█▅▃▂▄▆██▆▄▂▃▅█▇▅▃▁▃▆█▆▄▂▁'
page=1 dirty=1 info=0 roll=8 notice='' pulse=''
while :; do
    if ((dirty)); then
        dirty=0
        ((roll==8 || !roll)) && (:) # Bash refreshes LINES and COLUMNS after a child exits.
        render
    fi
    delay=0.2
    ((roll<8)) && delay=0.035
    IFS= read -rsn1 -t "$delay" key || {
        (($?>128)) || break
        if ((roll<8)); then ((++roll)); dirty=1; continue; fi
        if [[ -n $pulse && $dirty == 0 ]]; then
            waveform=${waveform:1}${waveform:0:1}
            printf '%s%s\e[0m' "$pulse" "$waveform"
        fi
        continue
    }
    if [[ $key == $'\e' ]]; then
        IFS= read -rsn2 -t 0.1 key || break
    fi
    notice=''
    case $key in
        i|I) info=$((1-info)); dirty=1 roll=8; continue ;;
        s|S) save_here; dirty=1 roll=8; continue ;;
        q|Q) break ;;
        ' '|''|l|n|'[C'|'[B'|OC|OB) page=$((page%pages+1)) ;;
        h|p|'[D'|'[A'|OD|OA) page=$(((page+pages-2)%pages+1)) ;;
        [1-9]) ((key<=pages)) && page=$key ;;
        0) page=$pages ;;
        *) continue ;;
    esac
    info=0 dirty=1 roll=8
    if [[ -z ${NO_MOTION:-} ]]; then
        case ${cards[page]} in
            volume|singles|duet|switches|calendar|git|dirs|sudo|pipes|monster|tools|repeat) roll=0 ;;
        esac
    fi
done
exit 0
}
