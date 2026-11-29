/*
 * HealthOmics network connectivity test.
 * One task tries each target URL (15 second timeout per address) and writes
 * connectivity.tsv (target, OK or FAIL, detail). The task always exits 0, so
 * the same workflow can be run in RESTRICTED and VPC mode and the outputs compared.
 * OK means a server answered (any HTTP status); FAIL means no connection.
 */
nextflow.enable.dsl = 2

params.targets   = 'https://ftp.ncbi.nlm.nih.gov/,http://ftp.ncbi.nlm.nih.gov/,https://s3.us-east-1.amazonaws.com/'
params.container = null
params.outdir    = '/mnt/workflow/pubdir'

if (!params.container) {
    error 'set --container to a private ECR image in the workflow Region that has python3'
}
if (!(params.targets ==~ /[A-Za-z0-9:\/._,?=&%-]+/)) {
    error 'targets must be a comma-separated list of URLs'
}

process CONNECTIVITY {
    container params.container
    cpus 2
    memory '4 GB'
    publishDir params.outdir, mode: 'copy'

    output:
    path 'connectivity.tsv'

    script:
    """
    python3 - <<'PY'
import socket, time, urllib.error, urllib.parse, urllib.request
TAB, NL = chr(9), chr(10)

def families(url):
    try:
        found = [a[0] for a in socket.getaddrinfo(urllib.parse.urlsplit(url).hostname, None, proto=socket.IPPROTO_TCP)]
    except OSError as err:
        return "DNS failed: " + type(err).__name__
    return "IPv4 " + str(found.count(socket.AF_INET)) + ", IPv6 " + str(found.count(socket.AF_INET6))

with open("connectivity.tsv", "w") as out:
    out.write("target" + TAB + "result" + TAB + "detail" + NL)
    for target in "${params.targets}".split(","):
        target = target.strip()
        if not target:
            continue
        start = time.time()
        try:
            with urllib.request.urlopen(target, timeout=15) as response:
                result, detail = "OK", "HTTP " + str(response.status)
        except urllib.error.HTTPError as err:
            result, detail = "OK", "HTTP " + str(err.code)
        except Exception as err:
            result, detail = "FAIL", type(err).__name__ + ": " + str(err)[:150]
        detail = detail + " (" + str(round(time.time() - start, 1)) + " s; " + families(target) + ")"
        detail = detail.replace(TAB, " ").replace(NL, " ")
        out.write(target + TAB + result + TAB + detail + NL)
PY
    cat connectivity.tsv
    """
}

workflow {
    CONNECTIVITY()
}
