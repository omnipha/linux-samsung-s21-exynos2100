// SPDX-License-Identifier: GPL-2.0
/*
 * ASoC machine driver for Samsung Galaxy S21 Ultra (Exynos 2100 / p3s)
 * with dual Cirrus Logic CS35L40 speaker amplifiers (#60 / #68).
 */

#include <linux/interrupt.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <sound/cs35l41.h>
#include <sound/pcm_params.h>
#include <sound/soc.h>

static const unsigned int p3s_cs35l40_channel_map[][2] = {
	{ 0, 1 }, /* cs35l40-bot (0x40) */
	{ 1, 0 }, /* cs35l40-rcv (0x41) */
};

static int p3s_cs35l40_hw_params(struct snd_pcm_substream *substream,
				 struct snd_pcm_hw_params *params)
{
	struct snd_soc_pcm_runtime *rtd = snd_soc_substream_to_rtd(substream);
	struct snd_soc_dai *codec_dai;
	int bclk, i, ret;

	bclk = snd_soc_params_to_bclk(params);
	if (bclk <= 0) {
		dev_err(rtd->dev, "Invalid BCLK frequency: %d\n", bclk);
		return -EINVAL;
	}

	for_each_rtd_codec_dais(rtd, i, codec_dai) {
		ret = snd_soc_dai_set_sysclk(codec_dai, CS35L41_CLKID_SCLK,
					     bclk, SND_SOC_CLOCK_IN);
		if (ret < 0) {
			dev_err(codec_dai->dev,
				"Failed to set DAI sysclk (%d): %d\n",
				bclk, ret);
			return ret;
		}

		ret = snd_soc_component_set_sysclk(codec_dai->component,
						   CS35L41_CLKID_SCLK, 0,
						   bclk, SND_SOC_CLOCK_IN);
		if (ret < 0) {
			dev_err(codec_dai->dev,
				"Failed to set component sysclk (%d): %d\n",
				bclk, ret);
			return ret;
		}

		if (i < ARRAY_SIZE(p3s_cs35l40_channel_map)) {
			unsigned int nslots =
				ARRAY_SIZE(p3s_cs35l40_channel_map[i]);

			ret = snd_soc_dai_set_channel_map(codec_dai, 0, NULL,
							  nslots,
							  p3s_cs35l40_channel_map[i]);
			if (ret < 0) {
				dev_err(codec_dai->dev,
					"Failed to set channel map: %d\n", ret);
				return ret;
			}
		}
	}

	return 0;
}

static const struct snd_soc_ops p3s_cs35l40_ops = {
	.hw_params = p3s_cs35l40_hw_params,
};

static const struct snd_soc_dapm_widget p3s_cs35l40_widgets[] = {
	SND_SOC_DAPM_SPK("SPK", NULL),
	SND_SOC_DAPM_SPK("RCV", NULL),
};

static int p3s_cs35l40_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct device_node *cpu_np, *codec_np;
	struct snd_soc_dai_link *link;
	struct snd_soc_card *card;
	int ret;

	card = devm_kzalloc(dev, sizeof(*card), GFP_KERNEL);
	link = devm_kzalloc(dev, sizeof(*link), GFP_KERNEL);
	if (!card || !link)
		return -ENOMEM;

	link->platforms = devm_kzalloc(dev, sizeof(*link->platforms), GFP_KERNEL);
	if (!link->platforms)
		return -ENOMEM;
	link->num_platforms = 1;

	card->dev = dev;
	card->owner = THIS_MODULE;
	card->name = "exynos2100-p3s";
	card->dapm_widgets = p3s_cs35l40_widgets;
	card->num_dapm_widgets = ARRAY_SIZE(p3s_cs35l40_widgets);
	card->dai_link = link;
	card->num_links = 1;

	ret = snd_soc_of_parse_card_name(card, "model");
	if (ret < 0)
		return ret;

	if (of_property_present(dev->of_node, "audio-routing")) {
		ret = snd_soc_of_parse_audio_routing(card, "audio-routing");
		if (ret < 0)
			return ret;
	}

	cpu_np = of_get_child_by_name(dev->of_node, "cpu");
	codec_np = of_get_child_by_name(dev->of_node, "codec");
	if (!cpu_np || !codec_np) {
		dev_err(dev, "Missing cpu or codec child DT node\n");
		ret = -EINVAL;
		goto err_put_nodes;
	}

	ret = snd_soc_of_get_dai_link_cpus(dev, cpu_np, link);
	if (ret < 0) {
		dev_err_probe(dev, ret, "Failed to resolve cpu sound-dai\n");
		goto err_put_nodes;
	}

	ret = snd_soc_of_get_dai_link_codecs(dev, codec_np, link);
	if (ret < 0) {
		dev_err_probe(dev, ret, "Failed to resolve codec sound-dai\n");
		goto err_put_cpus;
	}

	if (link->num_cpus != 1 || !link->num_codecs) {
		dev_err(dev, "Invalid DAI link counts (cpus=%u codecs=%u)\n",
			link->num_cpus, link->num_codecs);
		ret = -EINVAL;
		goto err_put_codecs;
	}

	snd_soc_dlc_use_cpu_as_platform(link->platforms, link->cpus);

	link->name = "Speaker";
	link->stream_name = "Speaker Playback";
	link->playback_only = 1;
	link->dai_fmt = SND_SOC_DAIFMT_DSP_A | SND_SOC_DAIFMT_NB_NF |
			SND_SOC_DAIFMT_CBC_CFC;
	link->ops = &p3s_cs35l40_ops;

	of_node_put(cpu_np);
	of_node_put(codec_np);
	cpu_np = NULL;
	codec_np = NULL;

	ret = snd_soc_register_card(card);
	if (ret < 0) {
		dev_err_probe(dev, ret, "Failed to register p3s ASoC card\n");
		goto err_put_codecs;
	}

	platform_set_drvdata(pdev, card);
	return 0;

err_put_codecs:
	snd_soc_of_put_dai_link_codecs(link);
err_put_cpus:
	snd_soc_of_put_dai_link_cpus(link);
err_put_nodes:
	of_node_put(cpu_np);
	of_node_put(codec_np);
	return ret;
}

static void p3s_cs35l40_remove(struct platform_device *pdev)
{
	struct snd_soc_card *card = platform_get_drvdata(pdev);
	struct snd_soc_dai_link *link = card->dai_link;

	snd_soc_unregister_card(card);
	snd_soc_of_put_dai_link_codecs(link);
	snd_soc_of_put_dai_link_cpus(link);
}

static const struct of_device_id p3s_cs35l40_of_match[] = {
	{ .compatible = "samsung,exynos2100-p3s-audio" },
	{ }
};
MODULE_DEVICE_TABLE(of, p3s_cs35l40_of_match);

static struct platform_driver p3s_cs35l40_driver = {
	.driver = {
		.name = "p3s-cs35l40-audio",
		.of_match_table = p3s_cs35l40_of_match,
		.pm = &snd_soc_pm_ops,
	},
	.probe = p3s_cs35l40_probe,
	.remove = p3s_cs35l40_remove,
};
module_platform_driver(p3s_cs35l40_driver);

MODULE_AUTHOR("Gregor Sprint <gregor@sprintcx.de>");
MODULE_DESCRIPTION("ASoC machine driver for Samsung p3s dual CS35L40 speakers");
MODULE_LICENSE("GPL");
