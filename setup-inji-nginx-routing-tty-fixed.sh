#!/usr/bin/env bash
# Inji/MOSIP single-node host Nginx + Certbot DNS-01 installation.
# Adapted from MOSIP k8s-infra v1.2.0.1-B3 without replacing nginx.conf.
set -Eeuo pipefail
umask 077

inji_nginx_log(){ printf '[NGINX %s] %s\n' "$(date -u '+%FT%TZ')" "$*"; }
inji_nginx_die(){ echo "NGINX ERROR: $*" >&2; return 1; }
inji_nginx_ask(){ local label="$1" default="$2" variable="$3" reply; if [[ -t 0 ]]; then read -r -p "$label [$default]: " reply; else reply=''; fi; printf -v "$variable" '%s' "${reply:-$default}"; }
inji_nginx_confirm(){ local label="$1" expected="$2" reply; [[ -t 0 ]] || { inji_nginx_die "Interactive confirmation required: $label"; return 1; }; read -r -p "$label (type $expected): " reply; [[ "$reply" == "$expected" ]] || { inji_nginx_die 'Not confirmed'; return 1; }; }
inji_nginx_ipv4(){ local ip="$1" part; local -a parts; [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1; IFS=. read -ra parts <<< "$ip"; for part in "${parts[@]}"; do ((10#$part <= 255)) || return 1; done; }
inji_nginx_domain(){ [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$1" == *.* && "$1" != *..* && "$1" != *.-* && "$1" != *-.* && "$1" != .* && "$1" != *. && ${#1} -le 253 ]]; }
inji_nginx_private_candidates(){ ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -5 | paste -sd, -; }
inji_nginx_service_list(){ kubectl get svc -A -o json | python3 -c '
import json,sys
for x in json.load(sys.stdin).get("items",[]):
 n=x["metadata"]["name"]; ns=x["metadata"]["namespace"]
 if "ingressgateway" not in n: continue
 for p in x["spec"].get("ports",[]):
  if p.get("port")==80 and p.get("nodePort"):
   print("%s/%s %s" % (ns,n,p["nodePort"]))
' ; }
inji_nginx_choose_ports(){
  local svc_lines public_default internal_default
  svc_lines="$(inji_nginx_service_list)" || return 1
  inji_nginx_log "Discovered Istio ingress NodePorts:"; printf '%s\n' "${svc_lines:-<none>}"
  public_default="$(printf '%s\n' "$svc_lines" | awk '$1 ~ /istio-ingressgateway$/ {print $2;exit}')"
  internal_default="$(printf '%s\n' "$svc_lines" | awk '$1 ~ /istio-ingressgateway-internal$/ {print $2;exit}')"
  [[ -n "$public_default" ]] || { inji_nginx_die 'Could not discover public Istio ingressgateway HTTP NodePort; inspect kubectl get svc -A'; return 1; }
  inji_nginx_ask 'Public Istio ingress HTTP NodePort' "$public_default" INJI_NGINX_PUBLIC_NODEPORT
  [[ "$INJI_NGINX_PUBLIC_NODEPORT" == "$public_default" ]] || { inji_nginx_die 'Requested public NodePort differs from discovered public service; refusing unverified port'; return 1; }
  if [[ -n "$internal_default" ]]; then
    inji_nginx_ask 'Internal Istio ingress HTTP NodePort (information only)' "$internal_default" INJI_NGINX_INTERNAL_NODEPORT
    [[ "$INJI_NGINX_INTERNAL_NODEPORT" == "$internal_default" ]] || { inji_nginx_die 'Requested internal NodePort differs from actual service'; return 1; }
  else INJI_NGINX_INTERNAL_NODEPORT=''; fi
}
inji_nginx_detect_vs_domains(){
  kubectl get virtualservices.networking.istio.io -A -o json | python3 -c 'import json,sys; print(",".join(sorted({h for i in json.load(sys.stdin)["items"] for h in i.get("spec",{}).get("hosts",[]) if "." in h and not h.startswith("*") and ".svc" not in h})))'
}
inji_istio_review(){
  python3 - "$1" <<'PYREVIEW'
import json, subprocess, sys, datetime, pathlib, os
mode=sys.argv[1]
def get(resource):
 return json.loads(subprocess.check_output(['kubectl','get',resource,'-A','-o','json']))['items']
def ident(x): return x['metadata']['namespace']+'/'+x['metadata']['name']
vs=get('virtualservices.networking.istio.io'); gw=get('gateways.networking.istio.io'); services=get('svc'); g={ident(x):x for x in gw}
for v in vs:
 s=v['spec']; n=v['metadata']['namespace']; refs=[r if '/' in r else n+'/'+r for r in s.get('gateways',[]) if r!='mesh']
 print(ident(v),'hosts=',s.get('hosts'),'missing gateways=',[r for r in refs if r not in g])
 for r in refs:
  if r in g: print('  gateway',r,'selector',g[r]['spec'].get('selector'),'servers',g[r]['spec'].get('servers'))
 for h in s.get('http',[]): print('  HTTP',json.dumps(h.get('match',[])), 'destinations',json.dumps(h.get('route',[])))
if mode!='repair': sys.exit(0)
# Repair only explicitly selected missing PUBLIC binding; never create internal wildcard gateway.
with open('/dev/tty','r') as tty_in, open('/dev/tty','w', buffering=1) as tty_out:
 def ask(q): print(q,file=tty_out,flush=True); return tty_in.readline().strip()
 name=ask('VirtualService namespace/name to repair (Enter to exit):')
 if not name: sys.exit(0)
 v=next((x for x in vs if ident(x)==name),None)
 if not v: sys.exit('Unknown VirtualService')
 n=v['metadata']['namespace']; s=v['spec']; refs=s.get('gateways',[])
 if n not in ('esignet','inji-certify','injiverify','injiweb') or not s.get('http') or s.get('tcp') or s.get('tls'): sys.exit('Only application HTTP VirtualServices supported')
 old=ask('Missing gateway reference exactly as listed in VirtualService:')
 if old not in refs or old=='mesh' or (old if '/' in old else n+'/'+old) in g or old.endswith('/internal') or old=='internal': sys.exit('Not an eligible missing public gateway reference')
 host=ask('Exact approved public DNS hostname:').lower()
 import re
 if not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',host): sys.exit('Invalid hostname')
 # Avoid altering a shared VS with other bindings or existing exact hosts.
 if refs!=[old] or s.get('hosts') not in (['*'],[host]): sys.exit('Shared or multi-host VirtualService: manual review required; no changes made')
 candidates=[x for x in services if ident(x)=='istio-system/istio-ingressgateway' and x['spec'].get('selector')]
 if len(candidates)!=1: sys.exit('Ingress selector not uniquely identified')
 selector=candidates[0]['spec']['selector']
 for x in gw:
  for server in x['spec'].get('servers',[]):
   if server.get('port',{}).get('number')==80 and any(p.split('/')[-1]=='*' or p.split('/')[-1]==host or (p.split('/')[-1].startswith('*.') and host.endswith(p.split('/')[-1][1:])) for p in server.get('hosts',[])): sys.exit('Overlapping Gateway '+ident(x)+'; manual review required')
 for h in s['http']:
  for route in h.get('route',[]):
   d=route['destination']; target=d['host'].split('.'); dn=target[1] if len(target)>1 else n
   if not any(ident(x)==dn+'/'+target[0] and any(p['port']==d.get('port',{}).get('number') for p in x['spec']['ports']) for x in services): sys.exit('Unverified backend service/port: '+d['host'])
 import hashlib
 gn='inji-repair-'+hashlib.sha256(name.encode()).hexdigest()[:12]
 new={'apiVersion':v['apiVersion'],'kind':'Gateway','metadata':{'name':gn,'namespace':n},'spec':{'selector':selector,'servers':[{'port':{'number':80,'name':'http','protocol':'HTTP'},'hosts':[n+'/'+host]}]}}
 patch={'metadata':{'resourceVersion':v['metadata']['resourceVersion']},'spec':{'hosts':[host],'gateways':[gn]}}
 print('Proposed gateway:',json.dumps(new)); print('Proposed patch:',json.dumps(patch)); print('Existing HTTP routes retained.')
 if ask('Approve public exposure of ALL existing HTTP paths (type REPAIR):')!='REPAIR': sys.exit(0)
 cmd=['kubectl','-n',n,'patch','virtualservice',v['metadata']['name'],'--type=merge','-p',json.dumps(patch)]
 subprocess.run(['kubectl','create','--dry-run=server','-f','-'],input=json.dumps(new),text=True,check=True)
 subprocess.run(cmd+['--dry-run=server'],check=True)
 os.umask(0o077); backup=pathlib.Path('/var/backups/inji-istio')/datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f'); backup.mkdir(parents=True); (backup/'virtualservice.json').write_text(json.dumps(v,indent=2)); print('Backup:',backup)
 subprocess.run(['kubectl','create','-f','-'],input=json.dumps(new),text=True,check=True)
 try: subprocess.run(cmd,check=True)
 except subprocess.CalledProcessError:
  subprocess.run(['kubectl','-n',n,'delete','gateway',gn],check=False); raise
 print('Repair applied. Validate actual application paths before public access.')
PYREVIEW
}

inji_nginx_validate_live(){
  nginx -t || return 1
  systemctl is-active nginx || return 1
  python3 - <<'PYVALIDATE'
import re,subprocess,pathlib
s=pathlib.Path('/etc/nginx/conf.d/inji-stack-reverse-proxy.conf').read_text()
listen=re.search(r'listen\s+([0-9.]+):(\d+)\s+ssl;',s)
if not listen: raise SystemExit('Cannot identify HTTPS listener')
ip,port=listen.groups(); hosts=sorted(set(' '.join(re.findall(r'server_name\s+([^;]+);',s)).split()))
for h in hosts:
 print(h,flush=True)
 subprocess.run(['curl','--connect-timeout','5','--max-time','15','--resolve',f'{h}:{port}:{ip}','-sS','-o','/dev/null','-w','HTTP=%{http_code} time=%{time_total}\n',f'https://{h}:{port}/'])
print('Root-path results only; verify application-specific paths and identity.')
PYVALIDATE
}

inji_nginx_routes(){
  local mode="$1" tmp d
  tmp=$(mktemp -d)
  kubectl get virtualservices.networking.istio.io -A -o json > "$tmp/vs" && kubectl get gateways.networking.istio.io -A -o json > "$tmp/gw" && kubectl get ingress -A -o json > "$tmp/ing" && kubectl get svc -A -o json > "$tmp/svc" && kubectl get endpointslices.discovery.k8s.io -A -o json > "$tmp/ep" || { rm -rf "$tmp"; return 1; }
  python3 - "$tmp" "$INJI_NGINX_DOMAINS" "$INJI_NGINX_PUBLIC_NODEPORT" "$mode" <<'PYROUTE'
import json,sys,os,subprocess,hashlib
p,domains,port,mode=sys.argv[1:]; domains=domains.split(',')
def load(n):
 with open(p+'/'+n) as f:return json.load(f)['items']
vs,gw,ing,svc,ep=map(load,['vs','gw','ing','svc','ep'])
def ident(x):return x['metadata']['namespace']+'/'+x['metadata']['name']
def match(pattern,h):return pattern=='*' or pattern==h or (pattern.startswith('*.') and h.endswith(pattern[1:]))
public=[s for s in svc if s['metadata']['name']=='istio-ingressgateway' and any(str(q.get('nodePort'))==port and q.get('port')==80 for q in s['spec']['ports'])]
if len(public)!=1 or not public[0]['spec'].get('selector'):sys.exit('Cannot uniquely identify ingress gateway selector')
selector=public[0]['spec']['selector']; ns=public[0]['metadata']['namespace']
print('Gateway selector:',selector)
plans=[]
for h in domains:
 existing=[v for v in vs if h in v['spec'].get('hosts',[])]
 wildcard=[v for v in vs if any(match(x,h) for x in v['spec'].get('hosts',[])) and v not in existing]
 if wildcard and not existing:
  print(h,'wildcard candidates only; routing NOT confirmed; run Istio preflight/review. No duplicate route created.')
  continue
 ingress=[i for i in ing if any(match(r.get('host',''),h) for r in i['spec'].get('rules',[]))]
 if existing:
  print(h,'existing VirtualServices:',', '.join(map(ident,existing)), '- preserved; verify gateway binding and HTTP route')
  continue
 if ingress:
  print(h,'existing Kubernetes Ingress:',', '.join(map(ident,ingress)), '- not duplicated; requires routing review')
  continue
 print(h,'has no matching VirtualService or Ingress')
 if mode!='apply':continue
 # Never guess which service or path should be exposed.
 with open('/dev/tty','r') as tty_in, open('/dev/tty','w', buffering=1) as tty_out:
  def ask(q):
   print(q,file=tty_out,flush=True);return tty_in.readline().strip()
  if ask('Create explicit HTTP route for '+h+'? Type YES, or Enter to skip:')!='YES':continue
  candidates=[s for s in svc if s['metadata']['namespace'] not in ('kube-system','istio-system','default') and s['spec'].get('type')!='ExternalName']
  print('\n'.join(ident(s)+' ports='+','.join(str(q['port']) for q in s['spec']['ports']) for s in candidates),file=tty_out,flush=True)
  dest=ask('Backend namespace/service (review exposure carefully):'); dp=ask('Backend HTTP service port:')
  selected=[s for s in candidates if ident(s)==dest and any(str(q['port'])==dp and q.get('protocol','TCP')=='TCP' for q in s['spec']['ports'])]
  if len(selected)!=1:sys.exit('Invalid service or port; no routes applied')
  dn,ds=dest.split('/')
  if not any(e['metadata']['namespace']==dn and e['metadata'].get('labels',{}).get('kubernetes.io/service-name')==ds and any(a.get('conditions',{}).get('ready') is True for a in e.get('endpoints',[])) for e in ep):sys.exit('Backend has no ready endpoints; no routes applied')
  prefix=ask('Allowed HTTP path prefix (e.g. / or /v1/esignet):')
  if not prefix.startswith('/') or any(c.isspace() for c in prefix):sys.exit('Invalid path prefix')
  if ask('Confirm public exposure '+h+prefix+' -> '+dest+':'+dp+' (type EXPOSE):')!='EXPOSE':continue
  name='inji-public-'+hashlib.sha256(h.encode()).hexdigest()[:16]
  # Avoid overlapping gateway servers even when no VirtualService exists.
  if any(any(match(x.split('/')[-1],h) for x in s.get('hosts',[])) for g in gw for s in g['spec'].get('servers',[])):sys.exit('Existing Gateway covers '+h+'; inspect and bind manually rather than create conflicting Gateway')
  meta={'name':name,'namespace':ns,'labels':{'app.kubernetes.io/managed-by':'inji-nginx-automation'}}
  plans.extend([{'apiVersion':'networking.istio.io/v1beta1','kind':'Gateway','metadata':meta,'spec':{'selector':selector,'servers':[{'port':{'number':80,'name':'http','protocol':'HTTP'},'hosts':[h]}]}},{'apiVersion':'networking.istio.io/v1beta1','kind':'VirtualService','metadata':meta,'spec':{'hosts':[h],'gateways':[name],'http':[{'match':[{'uri':{'prefix':prefix}}],'route':[{'destination':{'host':ds+'.'+dn+'.svc.cluster.local','port':{'number':int(dp)}}}]}]}}])
if plans:
 payload=json.dumps({'apiVersion':'v1','kind':'List','items':plans})
 subprocess.run(['kubectl','create','--dry-run=server','-f','-'],input=payload,text=True,check=True)
 subprocess.run(['kubectl','create','-f','-'],input=payload,text=True,check=True)
 print('Created explicit routes. Existing resources were not overwritten.')
PYROUTE
  local rc=$?; rm -rf "$tmp"; return "$rc"
}
inji_nginx_hostport_conflicts(){
  # RKE2 bundled ingress-nginx commonly claims 80/443 via hostPort and
  # containerd iptables DNAT, even when ss shows no listening userspace socket.
  kubectl get pods -A -o json | python3 -c '
import json,sys
for p in json.load(sys.stdin).get("items",[]):
 spec=p.get("spec",{}); owners=[]
 for c in spec.get("containers",[]):
  for port in c.get("ports",[]):
   if port.get("hostPort",0) in (80,443): owners.append("%s:%s" % (c.get("name"),port["hostPort"]))
 if owners:
  print(p["metadata"]["namespace"]+"/"+p["metadata"]["name"]+" "+",".join(owners))
' || true
}
inji_nginx_port_conflicts(){
  local pods sockets
  INJI_NGINX_USE_ALT_PORTS=NO
  pods="$(inji_nginx_hostport_conflicts)"
  if [[ -n "$pods" ]]; then
    echo 'Kubernetes hostPort 80/443 reservations detected:' >&2
    printf '%s\n' "$pods" >&2
    inji_nginx_log 'RKE2 ingress uses standard web ports. Selecting alternate Nginx ports; existing ingress will remain untouched.'
    INJI_NGINX_USE_ALT_PORTS=YES
  fi
  sockets="$(ss -H -lntp '( sport = :80 or sport = :443 )' 2>/dev/null || true)"
  if [[ -n "$sockets" ]] && printf '%s\n' "$sockets" | grep -v -i nginx >/dev/null; then
    printf 'Port 80/443 owner(s):\n%s\n' "$sockets" >&2
    INJI_NGINX_USE_ALT_PORTS=YES
  fi
}
inji_nginx_first_free_port(){
  local port owners
  for port in "$@"; do
    owners="$(ss -H -lntp "( sport = :$port )" 2>/dev/null || true)"
    if [[ -z "$owners" ]]; then printf '%s' "$port"; return 0; fi
  done
  return 1
}
inji_nginx_select_listen_ports(){
  local http_default=80 https_default=443 port owners
  if [[ "$INJI_NGINX_USE_ALT_PORTS" == YES ]]; then
    http_default="$(inji_nginx_first_free_port 8080 18080 9080 28080)" || { inji_nginx_die 'No free HTTP fallback port'; return 1; }
    https_default="$(inji_nginx_first_free_port 8443 18443 9443 28443)" || { inji_nginx_die 'No free HTTPS fallback port'; return 1; }
  fi
  inji_nginx_ask 'Host Nginx HTTP listen port' "${INJI_NGINX_HTTP_PORT:-$http_default}" INJI_NGINX_HTTP_PORT
  inji_nginx_ask 'Host Nginx HTTPS listen port' "${INJI_NGINX_HTTPS_PORT:-$https_default}" INJI_NGINX_HTTPS_PORT
  for port in "$INJI_NGINX_HTTP_PORT" "$INJI_NGINX_HTTPS_PORT"; do
    [[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || { inji_nginx_die "Invalid listen port $port"; return 1; }
    owners="$(ss -H -lntp "( sport = :$port )" 2>/dev/null || true)"
    if [[ -n "$owners" ]] && printf '%s\n' "$owners" | grep -vi nginx >/dev/null; then
      inji_nginx_die "Port $port already owned by non-Nginx process: $owners"; return 1
    fi
  done
  [[ "$INJI_NGINX_HTTP_PORT" != "$INJI_NGINX_HTTPS_PORT" ]] || { inji_nginx_die 'HTTP and HTTPS listen ports must differ'; return 1; }
  if [[ "$INJI_NGINX_USE_ALT_PORTS" == YES && ( "$INJI_NGINX_HTTP_PORT" == 80 || "$INJI_NGINX_HTTPS_PORT" == 443 ) ]]; then
    inji_nginx_die 'Cannot reuse RKE2-reserved port 80 or 443 on this host'; return 1
  fi
}
inji_nginx_preflight(){
  [[ $EUID -eq 0 ]] || { inji_nginx_die 'Run with sudo/root'; return 1; }
  for binary in kubectl python3 ip ss curl awk grep getent openssl; do command -v "$binary" >/dev/null || { inji_nginx_die "Missing command: $binary"; return 1; }; done
  kubectl get nodes >/dev/null || { inji_nginx_die 'Cannot access cluster with current kubeconfig'; return 1; }
  inji_nginx_port_conflicts || return 1
  inji_nginx_select_listen_ports || return 1
  inji_nginx_choose_ports || return 1
  local candidates default_ip default_domains base_input domains d
  candidates="$(inji_nginx_private_candidates)"
  default_ip="${INJI_NGINX_IP:-${candidates%%,*}}"
  inji_nginx_ask 'Nginx private/interface IP on this node' "$default_ip" INJI_NGINX_IP
  inji_nginx_ipv4 "$INJI_NGINX_IP" || { inji_nginx_die 'Invalid Nginx IP'; return 1; }
  ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$INJI_NGINX_IP" || { inji_nginx_die "Nginx IP $INJI_NGINX_IP is not on this VM"; return 1; }
  inji_nginx_ask 'Public IP used by DNS A records (can be NAT public IP)' "${INJI_NGINX_PUBLIC_IP:-$INJI_NGINX_IP}" INJI_NGINX_PUBLIC_IP
  inji_nginx_ipv4 "$INJI_NGINX_PUBLIC_IP" || { inji_nginx_die 'Invalid public IP'; return 1; }
  inji_nginx_ask 'Certificate base domain, e.g. onpremdev.idencode.link' "${INJI_NGINX_BASE_DOMAIN:-}" INJI_NGINX_BASE_DOMAIN
  inji_nginx_domain "$INJI_NGINX_BASE_DOMAIN" || { inji_nginx_die 'Invalid certificate base domain'; return 1; }
  default_domains="$(inji_nginx_detect_vs_domains)"
  [[ -n "${INJI_NGINX_DOMAINS:-}" ]] && default_domains="$INJI_NGINX_DOMAINS"
  inji_nginx_log "VirtualService hosts detected: ${default_domains:-none}"
  inji_nginx_ask 'Comma-separated PUBLIC DNS application hosts' "$default_domains" INJI_NGINX_DOMAINS
  [[ -n "$INJI_NGINX_DOMAINS" ]] || { inji_nginx_die 'At least one public hostname required'; return 1; }
  [[ "$INJI_NGINX_DOMAINS" != *[[:space:]]* ]] || { inji_nginx_die 'Spaces not allowed in comma-separated domain names'; return 1; }
  local -a hostnames; local IFS=,; read -ra hostnames <<< "$INJI_NGINX_DOMAINS"
  for d in "${hostnames[@]}"; do
    inji_nginx_domain "$d" || { inji_nginx_die "Invalid hostname: $d"; return 1; }
    if [[ ",$default_domains," != *",$d,"* ]]; then
      inji_nginx_log "NOTICE: $d is not currently listed in the discovered VirtualServices; Istio may return 404 until its routing is configured."
    fi
    # A wildcard *.base protects only exactly one subdomain level.
    [[ "$d" == "$INJI_NGINX_BASE_DOMAIN" || "$d" == *".$INJI_NGINX_BASE_DOMAIN" && "${d%.$INJI_NGINX_BASE_DOMAIN}" != *.* ]] || {
      inji_nginx_die "$d is not covered by *.$INJI_NGINX_BASE_DOMAIN and $INJI_NGINX_BASE_DOMAIN"; return 1;
    }
  done
  inji_nginx_routes inspect || return 1
  inji_nginx_ask 'Are valid SSL certificates already available? (yes/no)' "${INJI_NGINX_EXISTING_SSL:-}" INJI_NGINX_EXISTING_SSL
  case "${INJI_NGINX_EXISTING_SSL,,}" in
    yes|y)
      INJI_NGINX_EXISTING_SSL=yes
      inji_nginx_ask 'Existing SSL certificate/fullchain PEM path' "${INJI_NGINX_CERT_PATH:-/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/fullchain.pem}" INJI_NGINX_CERT_PATH
      inji_nginx_ask 'Existing SSL private key PEM path' "${INJI_NGINX_KEY_PATH:-/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/privkey.pem}" INJI_NGINX_KEY_PATH
      inji_nginx_validate_certificate || return 1
      inji_nginx_log 'Existing certificate selected: skipping Certbot and ACME TXT validation.' ;;
    no|n)
      INJI_NGINX_EXISTING_SSL=no
      INJI_NGINX_CERT_PATH="/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/fullchain.pem"
      INJI_NGINX_KEY_PATH="/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/privkey.pem"
      inji_nginx_ask 'Email for Lets Encrypt account' "${INJI_NGINX_EMAIL:-}" INJI_NGINX_EMAIL
      [[ "$INJI_NGINX_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { inji_nginx_die 'Valid email required'; return 1; } ;;
    *) inji_nginx_die 'Explicit yes/no certificate selection required'; return 1 ;;
  esac
  local nodes_json
  nodes_json="$(kubectl get nodes -o json)"
  local node_ips
  node_ips="$(printf '%s' "$nodes_json" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(",".join([a["address"] for n in d["items"] for a in n["status"]["addresses"] if a["type"]=="InternalIP"]))')"
  inji_nginx_ask 'Comma-separated RKE2 node internal IPs for upstream' "$node_ips" INJI_NGINX_NODE_IPS
  local -a nodelist; IFS=, read -ra nodelist <<< "$INJI_NGINX_NODE_IPS"
  for d in "${nodelist[@]}"; do inji_nginx_ipv4 "$d" || { inji_nginx_die "Invalid upstream IP $d"; return 1; }; done
  [[ ${#nodelist[@]} -gt 0 ]] || { inji_nginx_die 'No upstream nodes'; return 1; }
  inji_nginx_log 'DNS REQUIREMENTS (must be updated by DNS administrator):'
  printf '  %-44s A    %s\n' "${INJI_NGINX_BASE_DOMAIN}" "$INJI_NGINX_PUBLIC_IP"
  for d in "${hostnames[@]}"; do printf '  %-44s A    %s\n' "$d" "$INJI_NGINX_PUBLIC_IP"; done
  if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
  printf '\n  ACME TXT challenge name: _acme-challenge.%s\n' "$INJI_NGINX_BASE_DOMAIN"
  printf '  ACME TXT VALUE: generated by Certbot at issuance time (not predictable in advance).\n'
  printf '  For wildcard + apex, retain BOTH TXT values if Certbot requests two.\n'
  fi
  printf '  NAT FOR PUBLIC HTTPS: external TCP 443 -> %s:%s\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTPS_PORT"
  printf '  NAT FOR HTTP (optional): external TCP 80 -> %s:%s\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTP_PORT"
  if [[ "$INJI_NGINX_HTTPS_PORT" != 443 ]]; then
    echo '  WARNING: If the public IP is assigned directly (no NAT/LB), ordinary https://domain access requires a deliberate port-443 architecture change.'
  fi
  inji_nginx_log 'Current DNS A resolution (informational):'
  for d in "${hostnames[@]}"; do printf '  %s => %s\n' "$d" "$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}' || true)"; done
}
inji_nginx_validate_certificate(){
  local full="$INJI_NGINX_CERT_PATH" key="$INJI_NGINX_KEY_PATH" certpub keypub d sans
  local -a hosts
  for d in "$full" "$key"; do
    [[ "$d" =~ ^/[a-zA-Z0-9_./+-]+$ && -f "$d" && -r "$d" && -s "$d" ]] || { inji_nginx_die "Invalid or unreadable PEM path: $d"; return 1; }
  done
  openssl x509 -in "$full" -checkend 86400 -noout >/dev/null || { inji_nginx_die 'Certificate invalid or expires within 24 hours'; return 1; }
  # Verify validity start and DNS SAN coverage (no CN-only fallback).
  python3 - "$full" <<'PYVALID' || return 1
import subprocess,sys,datetime,email.utils
v=subprocess.check_output(['openssl','x509','-in',sys.argv[1],'-noout','-startdate'],text=True).strip().split('=',1)[1]
if email.utils.parsedate_to_datetime(v).astimezone(datetime.timezone.utc)>datetime.datetime.now(datetime.timezone.utc):
 sys.exit('Certificate is not yet valid')
PYVALID
  certpub="$(openssl x509 -in "$full" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)" || return 1
  keypub="$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | openssl dgst -sha256)" || { inji_nginx_die 'Private key unreadable or encrypted; supply a usable unencrypted PEM key'; return 1; }
  [[ "$certpub" == "$keypub" ]] || { inji_nginx_die 'Certificate and private key do not match'; return 1; }
  sans="$(openssl x509 -in "$full" -noout -ext subjectAltName)" || return 1
  [[ "$sans" == *DNS:* ]] || { inji_nginx_die 'Certificate has no DNS SAN'; return 1; }
  IFS=, read -ra hosts <<< "$INJI_NGINX_DOMAINS"
  for d in "${hosts[@]}"; do
    [[ "$(openssl x509 -in "$full" -noout -checkhost "$d")" == *'does match certificate' ]] || { inji_nginx_die "Certificate does not cover $d"; return 1; }
  done
  inji_nginx_log "Certificate and private key validated: $full"
  openssl x509 -in "$full" -noout -subject -enddate
}
inji_nginx_ensure_packages(){
  local -a packages=()
  export DEBIAN_FRONTEND=noninteractive
  command -v nginx >/dev/null || packages+=(nginx)
  if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
    command -v certbot >/dev/null || packages+=(certbot)
    command -v dig >/dev/null || packages+=(dnsutils)
  fi
  ((${#packages[@]})) || return 0
  command -v apt-get >/dev/null || { inji_nginx_die 'Requires Ubuntu/Debian apt-get'; return 1; }
  apt-get update && apt-get install -y "${packages[@]}"
}
inji_nginx_ensure_certificate(){
  if [[ "$INJI_NGINX_EXISTING_SSL" == yes ]]; then
    inji_nginx_validate_certificate
    return $?
  fi
  inji_nginx_log 'Certbot MANUAL DNS-01 will now print the TXT record value(s).'
  inji_nginx_log "Update _acme-challenge.$INJI_NGINX_BASE_DOMAIN in Route53/DNS as instructed and confirm propagation before pressing Enter."
  inji_nginx_log 'For two challenges with the same TXT name, keep both TXT values until Certbot finishes.'
  inji_nginx_confirm 'Begin interactive ACME DNS-01 certificate issuance' CERTBOT || return 1
  certbot certonly --manual --preferred-challenges dns \
    --agree-tos --no-eff-email --email "$INJI_NGINX_EMAIL" \
    --cert-name "$INJI_NGINX_BASE_DOMAIN" --force-renewal \
    -d "*.$INJI_NGINX_BASE_DOMAIN" -d "$INJI_NGINX_BASE_DOMAIN" || return 1
  inji_nginx_validate_certificate
}
inji_nginx_write_config(){
  local target=/etc/nginx/conf.d/inji-stack-reverse-proxy.conf temp backup_name conf_dir=/etc/nginx/conf.d
  local d; local -a nodelist hostnames
  local IFS=,; read -ra nodelist <<< "$INJI_NGINX_NODE_IPS"; read -ra hostnames <<< "$INJI_NGINX_DOMAINS"
  local public_hosts="${hostnames[*]}"; public_hosts="${public_hosts//,/ }"
  mkdir -p "$conf_dir" /var/backups/inji-nginx
  local nginx_conf=/etc/nginx/nginx.conf
  [[ -f "$nginx_conf" ]] || { inji_nginx_die 'Nginx main configuration missing'; return 1; }
  nginx -T 2>&1 | grep -Eq 'include /etc/nginx/conf.d/\*\.conf;' || { inji_nginx_die 'Existing Nginx does not include conf.d/*.conf; will not change main nginx.conf'; return 1; }
  temp="$(mktemp "$conf_dir/.inji-stack-XXXXXX")"
  {
    printf '# Generated by Inji MOSIP automation; adapted from mosip/k8s-infra v1.2.0.1-B3\n'
    printf 'upstream inji_istio_public_http {\n'
    for d in "${nodelist[@]}"; do printf '    server %s:%s max_fails=3 fail_timeout=10s;\n' "$d" "$INJI_NGINX_PUBLIC_NODEPORT"; done
    printf '    keepalive 32;\n}\n'
    printf 'map $http_upgrade $inji_ws_connection { default upgrade; "" close; }\n'
    printf 'server {\n    listen %s:%s;\n    server_name %s;\n    return 301 https://$host$request_uri;\n}\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTP_PORT" "$public_hosts"
    printf 'server {\n    listen %s:%s ssl;\n    server_name %s;\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTPS_PORT" "$public_hosts"
    printf '    ssl_certificate %s;\n' "$INJI_NGINX_CERT_PATH"
    printf '    ssl_certificate_key %s;\n' "$INJI_NGINX_KEY_PATH"
    cat <<'NGINX'
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 50m;
    proxy_read_timeout 120s;
    proxy_connect_timeout 30s;
    proxy_send_timeout 120s;
    location / {
        proxy_pass http://inji_istio_public_http;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $inji_ws_connection;
    }
}
NGINX
  } > "$temp"
  chmod 600 "$temp"
  # nginx -t fails if another Nginx server exists with same upstream names; stop safely.
  backup_name=""
  if [[ -f "$target" ]]; then
    backup_name="/var/backups/inji-nginx/inji-stack-reverse-proxy-$(date +%Y%m%d-%H%M%S).conf"
    cp -a "$target" "$backup_name"
  fi
  mv -f "$temp" "$target"
  if ! nginx -t; then
    if [[ -n "$backup_name" ]]; then cp -a "$backup_name" "$target"; else rm -f "$target"; fi
    nginx -t || true
    inji_nginx_die "Nginx syntax failed; restored previous configuration ($backup_name)"
    return 1
  fi
  systemctl enable nginx >/dev/null
  if ! { if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi; }; then
    if [[ -n "$backup_name" ]]; then cp -a "$backup_name" "$target"; else rm -f "$target"; fi
    systemctl reload nginx || true
    inji_nginx_die 'Nginx reload failed; restored previous configuration'
    return 1
  fi
  inji_nginx_log "Nginx configured at $target (backup: ${backup_name:-none})"
}
inji_nginx_status(){
  systemctl status nginx --no-pager || true
  [[ -f /etc/nginx/conf.d/inji-stack-reverse-proxy.conf ]] && grep -E '^ *listen|^ *server_name|^ *server ' /etc/nginx/conf.d/inji-stack-reverse-proxy.conf || true
}
inji_nginx_main(){
  local mode="${1:---install}"
  case "$mode" in
    --istio-preflight) inji_istio_review inspect ;;
    --istio-repair) inji_istio_review repair ;;
    --nginx-validate) inji_nginx_validate_live ;;
    --status) inji_nginx_status ;;
    --preflight) inji_nginx_preflight ;;
    --install)
      inji_nginx_preflight || return 1
      inji_nginx_log 'This is the SINGLE-NODE test deployment. No PostgreSQL/ActiveMQ TCP listener will be exposed.'
      inji_nginx_confirm "Install host Nginx on $INJI_NGINX_IP and configure selected SSL certificate for $INJI_NGINX_BASE_DOMAIN" INSTALL_NGINX || return 1
      inji_nginx_routes apply || return 1
      inji_nginx_ensure_packages || return 1
      inji_nginx_ensure_certificate || return 1
      inji_nginx_write_config || return 1
      inji_nginx_log 'Public HTTPS reverse proxy configured.'
      if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
        inji_nginx_log 'Manual DNS-01 does NOT renew automatically; configure DNS API automation for unattended renewal.'
      else
        inji_nginx_log 'Existing certificate retained; renewal remains the responsibility of its existing certificate manager.'
      fi
      inji_nginx_log "Verify: systemctl status nginx; nginx -t; curl -kI --resolve <domain>:$INJI_NGINX_HTTPS_PORT:$INJI_NGINX_IP https://<domain>:$INJI_NGINX_HTTPS_PORT/"
      ;;
    *) echo "Usage: $0 [--install|--preflight|--status]" >&2; return 2;;
  esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then inji_nginx_main "$@"; fi

