#!/usr/bin/env bash
set -Eeuo pipefail
umask 027

if [[ "$(id -u)" -ne 0 ]]; then
    echo "请以 root 运行：sudo bash setup_deploy.sh 用户名/仓库名" >&2
    exit 1
fi
if [[ ! -t 0 ]]; then
    echo "请在服务器终端交互运行此脚本。" >&2
    exit 1
fi

default_repo="${1:-}"
read -r -p "GitHub 仓库（用户名/仓库名）${default_repo:+ [$default_repo]}: " input_repo
repo="${input_repo:-$default_repo}"
if [[ ! "$repo" =~ ^[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+$ || "${repo##*/}" == '.' || "${repo##*/}" == '..' ]]; then
    echo "仓库格式无效，请使用 用户名/仓库名。" >&2
    exit 1
fi
repo_name="${repo##*/}"
default_target="/www/wwwroot/${repo_name,,}"
read -r -p "项目目录 [$default_target]: " input_target
target_input="${input_target:-$default_target}"
if [[ "$target_input" != /* ]]; then
    echo "项目目录必须是绝对路径。" >&2
    exit 1
fi
target="$(realpath -m -- "$target_input")"
read -r -p "网站用户组 [www]: " input_group
group="${input_group:-www}"
if [[ ! "$group" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || ! getent group "$group" >/dev/null; then
    echo "用户组不存在或名称无效：$group" >&2
    exit 1
fi
if [[ "$target" == / || "$target" == /www || "$target" == /www/wwwroot || "$target" == /home || "$target" == /root || "$target" == *-shared ]]; then
    echo "项目目录不安全，请选择独立的项目目录。" >&2
    exit 1
fi
shared="${target}-shared"
if [[ -L "$shared" ]]; then
    echo "持久目录不能是符号链接：$shared" >&2
    exit 1
fi

if ! id deploy >/dev/null 2>&1; then
    useradd -m -s /bin/bash deploy
fi
usermod -aG "$group" deploy
home="$(getent passwd deploy | cut -d: -f6)"
if [[ -z "$home" || ! -d "$home" ]]; then
    echo "deploy 用户的主目录不存在。" >&2
    exit 1
fi
install -d -o deploy -g "$(id -gn deploy)" -m 700 "$home/.ssh"

login_key="$home/deploy_login"
if [[ ! -f "$login_key" ]]; then
    sudo -u deploy ssh-keygen -q -t ed25519 -N '' -f "$login_key" -C github-actions-deploy
fi
if [[ ! -f "$login_key.pub" ]]; then
    echo "登录公钥不存在：$login_key.pub" >&2
    exit 1
fi
touch "$home/.ssh/authorized_keys"
chown deploy:"$(id -gn deploy)" "$home/.ssh/authorized_keys"
chmod 600 "$home/.ssh/authorized_keys"
if ! grep -qxF -f "$login_key.pub" "$home/.ssh/authorized_keys"; then
    cat "$login_key.pub" >> "$home/.ssh/authorized_keys"
fi

hash="$(printf '%s' "$repo" | sha256sum | cut -c1-12)"
host_alias="github-deploy-$hash"
repo_key="$home/.ssh/id_ed25519_$hash"
if [[ ! -f "$repo_key" ]]; then
    sudo -u deploy ssh-keygen -q -t ed25519 -N '' -f "$repo_key" -C "github-deploy-$repo"
fi
if [[ ! -f "$repo_key.pub" ]]; then
    echo "仓库公钥不存在：$repo_key.pub" >&2
    exit 1
fi
config="$home/.ssh/config"
touch "$config"
chown deploy:"$(id -gn deploy)" "$config"
chmod 600 "$config"
if ! grep -qxF "Host $host_alias" "$config"; then
    cat >> "$config" <<EOF

Host $host_alias
    HostName github.com
    User git
    IdentityFile $repo_key
    IdentitiesOnly yes
EOF
fi

known_hosts="$home/.ssh/known_hosts"
touch "$known_hosts"
chown deploy:"$(id -gn deploy)" "$known_hosts"
chmod 600 "$known_hosts"
if ! ssh-keygen -F github.com -f "$known_hosts" >/dev/null; then
    keyscan="$(mktemp "$home/.ssh/github-host.XXXXXXXX")"
    trap 'rm -f -- "$keyscan"' EXIT
    ssh-keyscan -T 10 -t ed25519 github.com > "$keyscan"
    if [[ ! -s "$keyscan" ]]; then
        echo "无法获取 GitHub SSH 主机公钥。" >&2
        exit 1
    fi
    echo "请核对以下 GitHub SSH 指纹与 GitHub 官方文档："
    ssh-keygen -lf "$keyscan"
    echo "https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints"
    read -r -p "指纹一致并信任该主机？[y/N]: " answer
    if [[ ! "$answer" =~ ^[yY]([eE][sS])?$ ]]; then
        echo "未确认 GitHub 主机指纹，停止初始化。" >&2
        exit 1
    fi
    cat "$keyscan" >> "$known_hosts"
    rm -f -- "$keyscan"
    trap - EXIT
fi

echo "步骤 1：打开 https://github.com/$repo/settings/keys"
echo "选择 Add deploy key，添加下面的公钥，不要勾选 Allow write access："
cat "$repo_key.pub"
read -r -p "添加完成后按 Enter 继续..."

repo_url="git@$host_alias:$repo.git"
if [[ -e "$target" && ! -d "$target" ]]; then
    echo "项目路径不是目录：$target" >&2
    exit 1
fi
if [[ -d "$target/.git" ]]; then
    origin="$(sudo -u deploy git -C "$target" remote get-url origin)"
    if [[ "$origin" != "$repo_url" && "$origin" != "git@github.com:$repo.git" && "$origin" != "https://github.com/$repo.git" ]]; then
        echo "已有项目的 origin 与指定仓库不符，未修改该目录。" >&2
        exit 1
    fi
    if [[ -n "$(sudo -u deploy git -C "$target" status --porcelain --untracked-files=no)" ]]; then
        echo "已有项目包含未提交的代码修改，未覆盖。" >&2
        exit 1
    fi
    sudo -u deploy git -C "$target" pull --ff-only
else
    if [[ -d "$target" ]] && [[ -n "$(find "$target" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        echo "目标目录非空且不是已配置的 Git 仓库，未删除或覆盖；请选择空目录。" >&2
        exit 1
    fi
    install -d -o deploy -g "$group" -m 2755 "$target"
    sudo -u deploy git clone "$repo_url" "$target"
fi

if [[ ! -d "$shared" ]]; then
    install -d -o deploy -g "$group" -m 2770 "$shared"
fi
if ! sudo -u deploy test -w "$shared"; then
    echo "持久目录不可写：$shared；未修改已有目录的权限。" >&2
    exit 1
fi

if [[ -f "$target/artisan" ]]; then
    for path in storage/framework/cache/data storage/framework/sessions storage/framework/views storage/logs bootstrap/cache; do
        sudo -u deploy install -d -m 2775 "$target/$path"
    done
fi
if [[ ! -f "$target/scripts/init.sh" ]]; then
    echo "未找到项目初始化脚本：$target/scripts/init.sh" >&2
    exit 1
fi
echo "以 deploy 用户运行项目初始化脚本..."
(cd "$target" && sudo -u deploy env APP_SHARED_DIR="$shared" bash scripts/init.sh)

if [[ -f "$target/scripts/install-services.sh" ]]; then
    echo "项目提供了后台服务安装脚本：$target/scripts/install-services.sh"
    read -r -p "信任该仓库并以 root 安装项目后台服务？[y/N]: " answer
    if [[ ! "$answer" =~ ^[yY]([eE][sS])?$ ]]; then
        echo "后台服务尚未安装；请审核后手动运行 $target/scripts/install-services.sh。" >&2
        exit 1
    fi
    bash "$target/scripts/install-services.sh"
fi
echo "初始化完成：$target"
echo "持久目录：$shared"
echo
echo "步骤 2：配置 GitHub Actions 自动部署（项目必须提供对应的部署工作流）。"
echo "打开 https://github.com/$repo/settings/secrets/actions ，选择 New repository secret。"
echo "如果项目工作流使用以下名称，请逐项添加："
echo "  SERVER_HOST：GitHub Actions 可以连接的服务器 IP 或域名"
echo "  SERVER_USER：deploy"
echo "  SERVER_PORT：SSH 端口；使用 22 时可不设置"
echo "  SSH_PRIVATE_KEY：服务器登录私钥，保留完整内容，包括首尾行"
echo "  SERVER_KNOWN_HOSTS：服务器 SSH 主机公钥的 known_hosts 格式"
echo
echo "获取 SERVER_KNOWN_HOSTS：在可信的电脑终端运行以下命令，替换端口和地址："
echo "  ssh-keyscan -t ed25519 -p 端口 服务器地址 > server_known_hosts"
echo "  ssh-keygen -lf server_known_hosts"
echo "  cat server_known_hosts"
echo "将公钥指纹与服务器上 SSH 主机公钥的指纹通过可信渠道核对后，再复制文件中的整行。"
echo "例如服务器使用默认 Ed25519 主机密钥时，可在服务器运行："
echo "  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
echo "非默认 SSH 配置请核对实际使用的主机密钥；不可仅凭 ssh-keyscan 的输出信任主机。"
read -r -p "现在显示 SSH_PRIVATE_KEY 以便复制到 GitHub Secrets？[y/N]: " answer
if [[ "$answer" =~ ^[yY]([eE][sS])?$ ]]; then
    echo "请勿将私钥发送到聊天、提交到仓库或泄露终端记录："
    cat "$login_key"
fi
echo
echo "如果项目工作流要求 DEPLOY_ENABLED，请在 Secrets and variables → Actions → Variables 中"
echo "添加仓库变量 DEPLOY_ENABLED，值设为 true；确认服务器和上述 Secrets 已配置完成后再开启。"
echo "变量本身不会触发部署；需要推送代码或手动运行项目工作流。"
read -r -p "完成或记下以上 GitHub 配置后，按 Enter 退出..."
