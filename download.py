import os
import requests

os.makedirs("raw_pdfs", exist_ok=True)

AWS_PDF_URLS = {
    # Core Well-Architected Framework & Pillars
    "wa_framework": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/framework/wellarchitected-framework.pdf",
    "wa_userguide": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/userguide/wellarchitected-ug.pdf",
    "wa_operational_excellence": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/operational-excellence-pillar/wellarchitected-operational-excellence-pillar.pdf",
    "wa_security": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/security-pillar/wellarchitected-security-pillar.pdf",
    "wa_reliability": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/reliability-pillar/wellarchitected-reliability-pillar.pdf",
    "wa_performance": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/performance-efficiency-pillar/wellarchitected-performance-efficiency-pillar.pdf",
    "wa_cost_optimization": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/cost-optimization-pillar/wellarchitected-cost-optimization-pillar.pdf",
    "wa_sustainability": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/sustainability-pillar/wellarchitected-sustainability-pillar.pdf",
    
    # Specialized Well-Architected Lenses
    "wa_ml_lens": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/machine-learning-lens/wellarchitected-machine-learning-lens.pdf",
    "wa_genai_lens": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/generative-ai-lens/generative-ai-lens.pdf",
    "wa_serverless_lens": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/serverless-applications-lens/wellarchitected-serverless-applications-lens.pdf",
    "wa_saas_lens": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/saas-lens/wellarchitected-saas-lens.pdf",
    "wa_data_analytics_lens": "https://docs.aws.amazon.com/pdfs/wellarchitected/latest/analytics-lens/wellarchitected-analytics-lens.pdf",

    # Core AWS Whitepapers
    "wp_aws_overview": "https://docs.aws.amazon.com/pdfs/whitepapers/latest/aws-overview/aws-overview.pdf",
    "wp_security_processes": "https://docs.aws.amazon.com/pdfs/whitepapers/latest/aws-security-best-practices/aws-security-best-practices.pdf",
    "wp_disaster_recovery": "https://docs.aws.amazon.com/pdfs/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-workloads-on-aws.pdf",

    # Intentional Duplicate / Older Revision for Step 1 Deduplication Testing
    "wa_framework_old_rev": "https://docs.aws.amazon.com/pdfs/wellarchitected/2024-06-27/framework/wellarchitected-framework-2024-06-27.pdf",
}

for name, url in AWS_PDF_URLS.items():
    out_path = f"raw_pdfs/{name}.pdf"
    try:
        r = requests.get(url, timeout=60)
        if r.status_code == 200 and r.content[:4] == b"%PDF":
            with open(out_path, "wb") as f:
                f.write(r.content)
            size_mb = len(r.content) / (1024 * 1024)
            print(f"Downloaded {name}.pdf ({size_mb:.2f} MB)")
        else:
            print(f"Skipped {name} (HTTP {r.status_code})")
    except Exception as e:
        print(f"Failed {name}: {e}")